//! Guest-only CPU accounting across async polls and host calls.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

/// Tracks time spent running guest Wasm code on a thread, excluding time
/// waiting to be polled again and time spent inside host calls.
#[derive(Default)]
pub struct Clock {
    ran: Duration,
    since: Option<Instant>,
    polled: bool,
    in_host: bool,
    #[cfg(test)]
    now_fn: Option<Arc<dyn Fn() -> Instant + Send + Sync>>,
}

impl Clock {
    #[cfg(test)]
    fn with_now(now_fn: Arc<dyn Fn() -> Instant + Send + Sync>) -> Self {
        Self {
            now_fn: Some(now_fn),
            ..Self::default()
        }
    }

    fn now(&self) -> Instant {
        #[cfg(test)]
        if let Some(f) = &self.now_fn {
            return f();
        }
        Instant::now()
    }

    fn run(&mut self) {
        if self.polled && !self.in_host && self.since.is_none() {
            self.since = Some(self.now());
        }
    }

    fn stop(&mut self) {
        if let Some(at) = self.since.take() {
            self.ran += self.now().saturating_duration_since(at);
        }
    }

    pub fn enter_host(&mut self) {
        self.stop();
        self.in_host = true;
    }

    pub fn leave_host(&mut self) {
        self.in_host = false;
        self.run();
    }

    pub fn guest(&self) -> Duration {
        self.ran
            + self
                .since
                .map_or(Duration::ZERO, |at| self.now().saturating_duration_since(at))
    }
}

/// Future wrapper that ticks [Clock] only while [inner] is actively polled.
pub struct Timed<F> {
    pub inner: Pin<Box<F>>,
    pub clock: Arc<Mutex<Clock>>,
}

impl<F: Future> Future for Timed<F> {
    type Output = F::Output;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        let _guard = PollGuard::enter(&this.clock);
        this.inner.as_mut().poll(cx)
    }
}

struct PollGuard<'a>(&'a Mutex<Clock>);

impl<'a> PollGuard<'a> {
    fn enter(clock: &'a Mutex<Clock>) -> Self {
        let mut c = clock.lock().unwrap_or_else(|e| e.into_inner());
        c.polled = true;
        c.run();
        Self(clock)
    }
}

impl Drop for PollGuard<'_> {
    fn drop(&mut self) {
        let mut c = self.0.lock().unwrap_or_else(|e| e.into_inner());
        c.stop();
        c.polled = false;
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::task::Waker;

    use super::*;

    struct YieldOnce(bool);

    impl Future for YieldOnce {
        type Output = ();

        fn poll(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<()> {
            if self.0 {
                Poll::Ready(())
            } else {
                self.0 = true;
                Poll::Pending
            }
        }
    }

    #[test]
    fn only_running_on_a_thread_counts_as_the_guests_time() {
        let origin = Instant::now();
        let millis = Arc::new(AtomicU64::new(0));
        let advance = {
            let millis = millis.clone();
            move |ms: u64| {
                millis.fetch_add(ms, Ordering::Relaxed);
            }
        };
        let now_fn = {
            let millis = millis.clone();
            Arc::new(move || origin + Duration::from_millis(millis.load(Ordering::Relaxed)))
        };

        let clock = Arc::new(Mutex::new(Clock::with_now(now_fn)));
        let c = clock.clone();
        let advance_inner = advance.clone();

        let mut fut = Timed {
            inner: Box::pin(async move {
                advance_inner(80);
                YieldOnce(false).await;
                c.lock().unwrap_or_else(|e| e.into_inner()).enter_host();
                advance_inner(200);
                assert_eq!(
                    c.lock().unwrap_or_else(|e| e.into_inner()).guest(),
                    Duration::from_millis(80)
                );
                c.lock().unwrap_or_else(|e| e.into_inner()).leave_host();
                advance_inner(25);
                assert_eq!(
                    c.lock().unwrap_or_else(|e| e.into_inner()).guest(),
                    Duration::from_millis(105)
                );
            }),
            clock: clock.clone(),
        };

        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);

        assert!(matches!(Pin::new(&mut fut).poll(&mut cx), Poll::Pending));
        assert_eq!(
            clock.lock().unwrap_or_else(|e| e.into_inner()).guest(),
            Duration::from_millis(80)
        );

        // Time while suspended between polls does not count toward guest time.
        advance(200);
        assert_eq!(
            clock.lock().unwrap_or_else(|e| e.into_inner()).guest(),
            Duration::from_millis(80)
        );

        assert!(matches!(Pin::new(&mut fut).poll(&mut cx), Poll::Ready(())));
        advance(150);
        assert_eq!(
            clock.lock().unwrap_or_else(|e| e.into_inner()).guest(),
            Duration::from_millis(105)
        );
    }

    #[tokio::test]
    async fn default_clock_tracks_monotonic_wall_time() {
        let clock = Arc::new(Mutex::new(Clock::default()));
        Timed {
            inner: Box::pin(async move {
                let start = Instant::now();
                while start.elapsed() < Duration::from_millis(5) {
                    std::thread::sleep(Duration::from_millis(1));
                }
            }),
            clock: clock.clone(),
        }
        .await;
        let guest = clock.lock().unwrap_or_else(|e| e.into_inner()).guest();
        assert!(guest >= Duration::from_millis(5), "{guest:?}");
    }
}
