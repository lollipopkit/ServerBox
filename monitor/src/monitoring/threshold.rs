//! Parses and evaluates Monitor alert thresholds.
//!
//! Supported formats include `>=80.5%` (percentage), `<100m` (size), `>10m/s`
//! (speed), and `>=32c` (temperature).
//!
//! Unlike the legacy Go implementation, this parser correctly handles a
//! leading `=` and compares temperature thresholds as temperatures.

use crate::monitoring::size::Size;
use crate::utils::error::{MonitorError, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompareType {
    Less,
    LessOrEqual,
    Equal,
    NotEqual,
    GreaterOrEqual,
    Greater,
}

impl CompareType {
    /// The operator [chars] begin with, and where what follows it does.
    /// `!=` is accepted only for plugin alert rules ([`Threshold::parse_any`]),
    /// not built-in host metric thresholds ([`Threshold::parse`]).
    fn of(chars: &[char], allow_not_equal: bool) -> (Self, usize) {
        match (chars.first(), chars.get(1)) {
            (Some('<'), Some('=')) => (Self::LessOrEqual, 2),
            (Some('<'), _) => (Self::Less, 1),
            (Some('>'), Some('=')) => (Self::GreaterOrEqual, 2),
            (Some('>'), _) => (Self::Greater, 1),
            (Some('!'), Some('=')) if allow_not_equal => (Self::NotEqual, 2),
            (Some('='), _) => (Self::Equal, 1),
            // Preserve the legacy default: a threshold without an operator
            // means "less than".
            _ => (Self::Less, 0),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThresholdType {
    Percent,
    Size,
    Speed,
    Temperature,
    /// No unit: only a plugin's metric is compared so.
    Number,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Threshold {
    pub threshold_type: ThresholdType,
    pub value: f64,
    pub compare_type: CompareType,
}

impl Threshold {
    pub fn parse(s: &str) -> Result<Threshold> {
        Self::parse_inner(s, false)
    }

    fn parse_inner(s: &str, allow_not_equal: bool) -> Result<Threshold> {
        let s = s.trim().to_lowercase();
        let chars: Vec<char> = s.chars().collect();
        let len = chars.len();
        if len == 0 {
            return Err(MonitorError::Monitoring("empty threshold".to_string()));
        }

        let (threshold_type, end_idx) = if s.contains('%') {
            (ThresholdType::Percent, len - 1)
        } else if s.ends_with("/s") {
            (ThresholdType::Speed, len - 2)
        } else if crate::monitoring::size::is_size_suffix(chars[len - 1]) {
            (ThresholdType::Size, len)
        } else if s.ends_with('c') {
            (ThresholdType::Temperature, len - 1)
        } else {
            return Err(MonitorError::Monitoring(format!("invalid threshold: {}", s)));
        };

        let (compare_type, start_idx) = CompareType::of(&chars, allow_not_equal);

        if start_idx >= end_idx {
            return Err(MonitorError::Monitoring(format!("invalid threshold: {}", s)));
        }
        let value_str: String = chars[start_idx..end_idx].iter().collect();
        let value_str = value_str.trim();

        let value = match threshold_type {
            ThresholdType::Size | ThresholdType::Speed => Size::parse(value_str)?.0 as f64,
            _ => value_str
                .parse()
                .ok()
                // `nan` and `inf` parse, and compare with nothing.
                .filter(|value: &f64| value.is_finite())
                .ok_or_else(|| MonitorError::Monitoring(format!("invalid threshold: {}", s)))?,
        };

        Ok(Threshold {
            threshold_type,
            value,
            compare_type,
        })
    }

    /// [`Threshold::parse`] for a value without a unit too (`>=20`, `<0.5`, `!=0`).
    pub fn parse_any(s: &str) -> Result<Threshold> {
        Self::parse_inner(s, true).or_else(|invalid| {
            let chars: Vec<char> = s.trim().chars().collect();
            let (compare_type, start_idx) = CompareType::of(&chars, true);
            let value = chars[start_idx..].iter().collect::<String>().trim().parse::<f64>();
            match value {
                Ok(value) if value.is_finite() => Ok(Threshold { threshold_type: ThresholdType::Number, value, compare_type }),
                _ => Err(invalid),
            }
        })
    }

    /// Returns whether `now` satisfies this threshold.
    pub fn is_true(&self, now: f64) -> bool {
        match self.compare_type {
            CompareType::Less => now < self.value,
            CompareType::LessOrEqual => now <= self.value,
            CompareType::Equal => now == self.value,
            CompareType::NotEqual => now != self.value,
            CompareType::GreaterOrEqual => now >= self.value,
            CompareType::Greater => now > self.value,
        }
    }
}
