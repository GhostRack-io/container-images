/// Writes one line to stderr, prefixed with the UTC time, for the
/// instance's container log.
macro_rules! log {
    ($($argument:tt)*) => {
        eprintln!("{} {}", crate::core::timestamp(), format_args!($($argument)*))
    };
}

mod child;
mod coordinator;
mod core;
mod dispatch;
mod orb;
mod wire;

use std::sync::Arc;

use tokio::signal::unix::{SignalKind, signal};

fn main() -> std::process::ExitCode {
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        eprintln!("could not initialize the guest runtime");
        return std::process::ExitCode::FAILURE;
    };
    let result = runtime.block_on(run());
    // An unread dispatch stdout can leave a blocking write on a Tokio
    // worker. Do not let it keep the dispatch alive past its deadline.
    runtime.shutdown_timeout(std::time::Duration::from_millis(100));
    match result {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            std::process::ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<(), &'static str> {
    let mut arguments = std::env::args_os().skip(1);
    let mode = arguments.next();
    if arguments.next().is_some() {
        return Err("expected orb, coordinator or dispatch mode");
    }
    let mode = mode.as_deref().and_then(std::ffi::OsStr::to_str);
    if mode == Some("dispatch") {
        return dispatch::run().await;
    }
    if !matches!(mode, Some("orb" | "coordinator")) {
        return Err("expected orb, coordinator or dispatch mode");
    }
    nix::sys::prctl::set_child_subreaper(true).map_err(|_| "could not configure child reaping")?;
    let mut term = signal(SignalKind::terminate()).map_err(|_| "could not handle SIGTERM")?;
    let mut interrupt = signal(SignalKind::interrupt()).map_err(|_| "could not handle SIGINT")?;
    let shutdown = async {
        tokio::select! {
            _ = term.recv() => (),
            _ = interrupt.recv() => (),
        }
    };
    if mode == Some("coordinator") {
        return coordinator::start(shutdown).await;
    }
    let core = Arc::new(core::Core::new()?);
    orb::run(&core, shutdown).await
}
