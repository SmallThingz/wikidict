//! Exact integer settings projection onto the native slider level.

// The pinned component stores levels as f32; every integer through 2^23 is
// exact. At history's upper end a whole carrier step spans <0.14 words.
const LOG_LEVELS: i32 = 1 << 23;

pub(crate) struct Scale {
    pub(crate) min: i32,
    pub(crate) max: i32,
    pub(crate) levels: i32,
    log_span: Option<f64>,
}

impl Scale {
    pub(crate) fn new(min: i32, max: i32, log: bool) -> Option<Self> {
        if min < 0
            || max <= min
            || max - min > LOG_LEVELS
            || (log && (min != 0 || max > 100_000))
        {
            return None;
        }
        Some(Self {
            min,
            max,
            levels: if log { LOG_LEVELS } else { max },
            log_span: log.then(|| f64::from(max).ln_1p()),
        })
    }

    pub(crate) fn encode(&self, value: i32) -> i32 {
        match self.log_span {
            Some(span) => (f64::from(value).ln_1p() / span * f64::from(self.levels)).round() as i32,
            None => value,
        }
    }

    pub(crate) fn decode(&self, level: i32) -> i32 {
        match self.log_span {
            Some(span) => (f64::from(level) / f64::from(self.levels) * span)
                .exp_m1()
                .round() as i32,
            None => level,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_settings_integer_has_an_exact_carrier_round_trip() {
        for (min, max, log) in [(0, 100_000, true), (0, 4096, true), (3, 50, false)] {
            let scale = Scale::new(min, max, log).unwrap();
            assert_eq!((scale.min, scale.max), (min, max));
            assert_eq!(scale.encode(min), min);
            assert_eq!(scale.encode(max), scale.levels);
            for value in min..=max {
                let level = scale.encode(value);
                assert_eq!((level as f32) as i32, level);
                assert_eq!(scale.decode(level), value);
            }
        }
    }

    #[test]
    fn midpoint_uses_existing_logarithmic_curve() {
        assert_eq!(Scale::new(0, 100_000, true).unwrap().decode(LOG_LEVELS / 2), 315);
        assert_eq!(Scale::new(0, 4096, true).unwrap().decode(LOG_LEVELS / 2), 63);
    }
}
