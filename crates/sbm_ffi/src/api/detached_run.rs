//! A script that outlives the request that started it, on a server reached
//! through its agent (crate::detached_run).

use flutter_rust_bridge::frb;

use crate::api::exec_session::SudoEntry;
use crate::detached_run as dr;
pub use crate::detached_run::RunState;

/// How a run is (mirrors crate::detached_run::RunState).
#[frb(mirror(RunState))]
pub enum _RunState {
    Running,
    /// With its exit status.
    Ended(i32),
    /// It did not end by itself: killed, or the machine restarted.
    Lost,
}

pub struct DetachedRunPoll {
    pub state: RunState,
    /// Its output from the offset asked for on.
    pub output: Vec<u8>,
    /// Whether nothing is to be asked for anymore.
    pub is_last: bool,
}

/// Starts the script it is given on stdin, after the password where [entry]
/// takes one.
#[frb(sync)]
pub fn detached_run_start_command(entry: SudoEntry) -> String {
    dr::start_command(entry)
}

/// The run that was started, from what [detached_run_start_command] printed;
/// null when none was.
#[frb(sync)]
pub fn detached_run_find(stdout: String) -> Option<String> {
    dr::find_run(&stdout).map(str::to_owned)
}

#[frb(sync)]
pub fn detached_run_poll_command(run: String, offset: i64) -> String {
    dr::poll_command(&run, offset.max(0) as u64)
}

/// Null when [detached_run_poll_command] did not get to answer.
#[frb(sync)]
pub fn detached_run_read_poll(stdout: String) -> Option<DetachedRunPoll> {
    let poll = dr::read_poll(&stdout)?;
    Some(DetachedRunPoll { is_last: poll.is_last(), state: poll.state, output: poll.output })
}

/// Ends all of [run], as far as it is still running, and removes its files.
#[frb(sync)]
pub fn detached_run_stop_command(run: String, entry: SudoEntry) -> String {
    dr::stop_command(&run, entry)
}
