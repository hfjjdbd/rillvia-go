use flutter_rust_bridge::frb;

#[derive(Debug, Default)]
pub struct ExtensionLog {
    pub level: String,
    pub text: String,
    pub truncated: bool,
}

#[derive(Debug, Default)]
pub struct ExtensionEvalResult {
    pub ok: bool,
    pub result_json: Option<String>,
    pub error: Option<String>,
    pub logs: Vec<ExtensionLog>,
    pub duration_ms: u32,
}

#[frb]
pub fn evaluate_extension(
    script: String,
    hook: String,
    context_json: String,
    memory_mib: Option<u32>,
    timeout_ms: Option<u32>,
) -> ExtensionEvalResult {
    crate::extension::evaluate(script, hook, context_json, memory_mib, timeout_ms)
}
