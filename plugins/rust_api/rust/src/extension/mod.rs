use crate::api::extension::{ExtensionEvalResult, ExtensionLog};
use rquickjs::{CatchResultExt, Context, Function, Runtime, Value};
use std::{
    cell::RefCell,
    rc::Rc,
    sync::{
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

#[derive(Default)]
struct Capture {
    lines: Vec<ExtensionLog>,
    bytes: usize,
}

impl Capture {
    fn push(&mut self, level: &str, mut text: String) {
        let left = 16384 - self.bytes;
        if self.lines.len() >= 64 || left == 0 {
            if let Some(last) = self.lines.last_mut() {
                last.truncated = true;
            }
            return;
        }
        let truncated = text.len() > left;
        if truncated {
            let mut end = left;
            while !text.is_char_boundary(end) {
                end -= 1;
            }
            text.truncate(end);
            text.shrink_to_fit();
        }
        self.bytes += text.len();
        self.lines.push(ExtensionLog {
            level: level.into(),
            text,
            truncated,
        });
    }
}

const MAX_WORKERS: usize = 2;
const INTERRUPT_GRACE: Duration = Duration::from_millis(100);
static WORKERS: AtomicUsize = AtomicUsize::new(0);

struct WorkerSlot(&'static AtomicUsize);

impl Drop for WorkerSlot {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Relaxed);
    }
}

fn failure(message: &str) -> ExtensionEvalResult {
    ExtensionEvalResult {
        error: Some(message.into()),
        ..Default::default()
    }
}

// 原生慢路径可能不检查 QuickJS 中断。调用方只等到截止时间，
// 名额由执行线程持有至沙盒销毁，不能在调用方超时后提前释放。
fn dispatch(
    workers: &'static AtomicUsize,
    cutoff: Instant,
    task: impl FnOnce() -> ExtensionEvalResult + Send + std::panic::UnwindSafe + 'static,
) -> ExtensionEvalResult {
    if workers
        .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
            (n < MAX_WORKERS).then_some(n + 1)
        })
        .is_err()
    {
        return failure("Extension worker limit reached");
    }
    let slot = WorkerSlot(workers);
    let (tx, rx) = mpsc::channel();
    let worker = thread::Builder::new()
        .name("extension-js".into())
        .stack_size(2 * 1024 * 1024)
        .spawn(move || {
            let result = std::panic::catch_unwind(task)
                .unwrap_or_else(|_| failure("Extension runtime panic"));
            drop(slot);
            let _ = tx.send(result);
        });
    if worker.is_err() {
        return failure("Cannot start extension worker");
    }
    match rx.recv_timeout(cutoff.saturating_duration_since(Instant::now())) {
        Ok(result) => result,
        Err(mpsc::RecvTimeoutError::Timeout) => failure("Extension host timeout"),
        Err(mpsc::RecvTimeoutError::Disconnected) => failure("Extension worker stopped"),
    }
}

pub fn evaluate(
    script: String,
    hook: String,
    input: String,
    memory: Option<u32>,
    timeout: Option<u32>,
) -> ExtensionEvalResult {
    let start = Instant::now();
    let ms = timeout
        .unwrap_or(if hook == "onAction" { 10000 } else { 3000 })
        .min(30000);
    let deadline = start + Duration::from_millis(ms.into());
    let mut result = dispatch(&WORKERS, deadline + INTERRUPT_GRACE, move || {
        if Instant::now() >= deadline {
            return failure("Extension timeout");
        }
        let capture = Rc::new(RefCell::new(Capture::default()));
        let run = run(
            &script,
            &hook,
            &input,
            memory.unwrap_or(64).min(128),
            deadline,
            capture.clone(),
        );
        let logs = std::mem::take(&mut capture.borrow_mut().lines);
        let mut result = ExtensionEvalResult {
            logs,
            ..Default::default()
        };
        if Instant::now() >= deadline {
            result.error = Some("Extension timeout".into());
        } else {
            match run {
                Ok(json) => {
                    result.ok = true;
                    result.result_json = Some(json);
                }
                Err(error) => result.error = Some(error.chars().take(1024).collect()),
            }
        }
        result
    });
    result.duration_ms = start.elapsed().as_millis() as u32;
    result
}

fn describe(e: rquickjs::CaughtError<'_>) -> String {
    match e {
        rquickjs::CaughtError::Exception(ex) => {
            ex.message().unwrap_or_else(|| "QuickJS exception".into())
        }
        rquickjs::CaughtError::Value(v) => v
            .as_string()
            .and_then(|s| s.to_string().ok())
            .unwrap_or_else(|| "Thrown value".into()),
        rquickjs::CaughtError::Error(err) => err.to_string(),
    }
}

fn run(
    script: &str,
    hook: &str,
    input: &str,
    memory: u32,
    deadline: Instant,
    capture: Rc<RefCell<Capture>>,
) -> Result<String, String> {
    if !matches!(hook, "onProfileBuild" | "onRenderCard" | "onAction") {
        return Err("Invalid extension hook".into());
    }
    if memory == 0 {
        return Err("Invalid memory limit".into());
    }
    let rt = Runtime::new().map_err(|e| e.to_string())?;
    rt.set_memory_limit(memory as usize * 1024 * 1024);
    rt.set_max_stack_size(256 * 1024);
    rt.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline)));
    let context = Context::full(&rt).map_err(|e| e.to_string())?;
    context.with(|ctx| {
        let console = rquickjs::Object::new(ctx.clone()).map_err(|e| e.to_string())?;
        let wrap: Function = ctx
            .eval(
                r#"write => (...args) => write(args.map(x =>
            typeof x === 'string' ? x : JSON.stringify(x)).join(' '))"#,
            )
            .catch(&ctx)
            .map_err(describe)?;
        for level in ["log", "info", "warn", "error"] {
            let cap = capture.clone();
            let write = Function::new(ctx.clone(), move |text: String| {
                cap.borrow_mut().push(level, text)
            })
            .map_err(|e| e.to_string())?;
            let logger: Function = wrap.call((write,)).catch(&ctx).map_err(describe)?;
            console.set(level, logger).catch(&ctx).map_err(describe)?;
        }
        ctx.globals()
            .set("console", console)
            .catch(&ctx)
            .map_err(describe)?;
        // 先冻结输入，再加载不可信脚本，避免其改写内建方法。
        let freeze: Function = ctx
            .eval(
                r#"(function freeze(x) {
            if (x && typeof x === 'object') {
                for (const child of Object.values(x)) freeze(child);
                Object.freeze(x);
            }
            return x;
        })"#,
            )
            .catch(&ctx)
            .map_err(describe)?;
        let data = ctx.json_parse(input).catch(&ctx).map_err(describe)?;
        let data: Value = freeze.call((data,)).catch(&ctx).map_err(describe)?;
        ctx.eval::<(), _>(script.as_bytes())
            .catch(&ctx)
            .map_err(describe)?;
        let entry: Function = ctx.eval(hook.as_bytes()).catch(&ctx).map_err(describe)?;
        let value: Value = entry.call((data,)).catch(&ctx).map_err(describe)?;
        let output = if let Some(p) = value.as_promise() {
            loop {
                if Instant::now() >= deadline {
                    return Err("Extension timeout".into());
                }
                if let Some(result) = p.result::<Value>() {
                    break result.catch(&ctx).map_err(describe)?;
                }
                if !ctx.execute_pending_job() {
                    return Err("Pending Promise: no runnable jobs".into());
                }
            }
        } else {
            value
        };
        let json = ctx
            .json_stringify(output)
            .catch(&ctx)
            .map_err(describe)?
            .ok_or("Expected JSON result")?
            .to_string()
            .map_err(|e| e.to_string())?;
        if json.len() > 4 * 1024 * 1024 {
            return Err("Extension result too large".into());
        }
        Ok(json)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    // Tests share the process-global worker cap (MAX_WORKERS); serialize eval
    // calls so multi-core `cargo test` runners do not trip capacity spuriously.
    static TEST_EVAL_LOCK: Mutex<()> = Mutex::new(());

    fn evaluate(
        script: &str,
        hook: &str,
        input: &str,
        memory: Option<u32>,
        timeout: Option<u32>,
    ) -> ExtensionEvalResult {
        let _guard = TEST_EVAL_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        super::evaluate(script.into(), hook.into(), input.into(), memory, timeout)
    }

    #[test]
    fn host_deadline_bounds_stuck_workers_and_keeps_the_next_slot_usable() {
        // 用不会响应 JS 中断的原生等待模拟慢路径，独立计数避免干扰并行测试。
        static TEST_WORKERS: AtomicUsize = AtomicUsize::new(0);
        let (release, blocked) = mpsc::channel::<()>();
        let start = Instant::now();
        let result = dispatch(
            &TEST_WORKERS,
            start + Duration::from_millis(40),
            move || {
                let _ = blocked.recv_timeout(Duration::from_secs(5));
                ExtensionEvalResult::default()
            },
        );
        assert!(!result.ok);
        assert_eq!(result.error.as_deref(), Some("Extension host timeout"));
        assert!(start.elapsed() < Duration::from_secs(1));
        assert_eq!(TEST_WORKERS.load(Ordering::Relaxed), 1);

        let next = dispatch(
            &TEST_WORKERS,
            Instant::now() + Duration::from_secs(1),
            || {
                let full = dispatch(
                    &TEST_WORKERS,
                    Instant::now() + Duration::from_secs(1),
                    || panic!("over capacity"),
                );
                assert_eq!(
                    full.error.as_deref(),
                    Some("Extension worker limit reached")
                );
                let json = run(
                    "function onProfileBuild(){return {warnings:['next']}}",
                    "onProfileBuild",
                    "{}",
                    8,
                    Instant::now() + Duration::from_secs(1),
                    Rc::default(),
                )
                .unwrap();
                ExtensionEvalResult {
                    ok: true,
                    result_json: Some(json),
                    ..Default::default()
                }
            },
        );
        assert_eq!(
            next.result_json.as_deref(),
            Some(r#"{"warnings":["next"]}"#)
        );
        release.send(()).unwrap();
        let end = Instant::now() + Duration::from_secs(1);
        while TEST_WORKERS.load(Ordering::Relaxed) != 0 && Instant::now() < end {
            thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(TEST_WORKERS.load(Ordering::Relaxed), 0);
    }

    fn build(body: &str) -> ExtensionEvalResult {
        evaluate(
            &format!("function onProfileBuild(c) {{ {body} }}"),
            "onProfileBuild",
            r#"{"a":[1]}"#,
            Some(8),
            Some(500),
        )
    }

    #[test]
    fn hooks_and_frozen_context() {
        assert_eq!(
            build("try {c.a[0]=5} catch {} return c.a")
                .result_json
                .as_deref(),
            Some("[1]")
        );
        assert_eq!(
            evaluate(
                "const onRenderCard=async()=>{await 1; return {title:'OK'}}",
                "onRenderCard",
                "{}",
                None,
                None
            )
            .result_json
            .as_deref(),
            Some(r#"{"title":"OK"}"#)
        );
        assert!(
            evaluate(
                "function onAction(){return true}",
                "onAction",
                "{}",
                None,
                None
            )
            .ok
        );
        assert!(!evaluate("", "eval", "{}", None, None).ok);
        assert!(build("return new Promise(()=>{})")
            .error
            .unwrap()
            .contains("Pending"));
    }

    #[test]
    fn timeout() {
        for code in [
            "while(true){}",
            "const f=()=>{Promise.resolve().then(f)}; f(); return new Promise(()=>{})",
        ] {
            let error = build(code).error.unwrap();
            assert!(error.contains("timeout"), "{error}");
        }
    }

    #[test]
    fn memory_limit() {
        let err = build("return new ArrayBuffer(32*1024*1024)").error.unwrap();
        assert!(
            err.to_lowercase().contains("memory") || err.contains("alloc"),
            "{err}"
        );
    }

    #[test]
    fn errors_and_isolation() {
        assert!(build("return !!!}").error.is_some());
        assert!(build("throw new Error('oops')")
            .error
            .unwrap()
            .contains("oops"));
        assert!(build("globalThis.x=1; return true").ok);
        assert_eq!(
            build("return typeof x").result_json.as_deref(),
            Some("\"undefined\"")
        );
    }

    #[test]
    fn limited_logs() {
        let r = build("console.log(1); console.warn('hi'); console.info({a:1}); console.error('汐'.repeat(18000));return {}");
        assert_eq!(r.logs[1].level, "warn");
        assert!(r.logs[3].truncated);
        assert!(r.logs.iter().map(|l| l.text.len()).sum::<usize>() <= 16384);
        let r = build("for(let i=0;i<65;i++)console.log(i);return {}");
        assert_eq!(r.logs.len(), 64);
        assert!(r.logs[63].truncated);
    }
}
