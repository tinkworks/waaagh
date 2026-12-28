//! A trained model's opinion of a question.

use crate::features::{ALWAYS_ASKED, Alert, SCHEMA};
use std::path::Path;
use tot_model::math::logistic;
use tot_model::record::{RecordModel, extract, feature_names, fits};
use tot_model::{Driver, Limits, ModelId, load_file};
use waaagh_lane::judge::{Finding, Weight};

/// A model file made by `tot train` for the schema `shell_alert`, positive for `real`.
#[derive(Debug)]
pub struct Advisor(RecordModel);

/// The model's opinion.
#[derive(Debug, Clone, PartialEq)]
pub struct Opinion {
    /// How likely the owner is to say no, from 0 to 1.
    pub real: f64,
    /// It is below the model's threshold, and no rule of the question is one that is always asked.
    pub quiet: bool,
    /// What moved the score most, as `feature` names.
    pub because: Vec<String>,
}

impl Advisor {
    /// Reads the model at `path`, whose id is `pin`. The file next to it, `<path>.id`, holds the pin
    /// when it is not given.
    pub fn load(path: &Path, pin: Option<&str>) -> Result<Advisor, String> {
        let pin = match pin {
            Some(p) => p.to_owned(),
            None => std::fs::read_to_string(path.with_extension("json.id")).map_err(|e| format!("{}.id: {e}", path.display()))?,
        };
        let pin = ModelId::parse(pin.trim()).map_err(|e| format!("the model's id: {e}"))?;
        let model = load_file(path, &pin, &Limits::default()).map_err(|e| format!("{}: {e}", path.display()))?;
        fits(model, &SCHEMA).map(Advisor).map_err(|e| format!("{}: {e}", path.display()))
    }

    /// Scores a question raised by `findings`. An error is no opinion: the question is asked.
    pub fn opinion(&self, alert: &Alert, findings: &[Finding]) -> Result<Opinion, String> {
        let x = extract(&SCHEMA, &alert.record).map_err(|e| format!("{e:?}"))?;
        let d = self.0.evaluate(&x).map_err(|e| e.to_string())?;
        let names = feature_names(&SCHEMA);
        let because = d.drivers(3).iter().map(Driver::feature).filter_map(|i| names.get(i as usize).cloned()).collect();
        let owners = findings.iter().any(|f| ALWAYS_ASKED.contains(&f.rule) || matches!(f.weight, Weight::Deny | Weight::Code));
        Ok(Opinion { real: logistic(d.margin()), quiet: !d.positive() && !owners && !findings.is_empty(), because })
    }
}
