//! omlx — a lightweight client for a local OMLX (MLX) model server.
//!
//! One binary, three subcommands, no runtime: `models`, `chat`, `serve`.

mod catalog;
mod chat;
mod config;
mod config_cmd;
mod http;
mod models;
mod serve;
mod sse;

use std::process::ExitCode;

const VERSION: &str = env!("CARGO_PKG_VERSION");

const USAGE: &str = "\
omlx — lightweight client for a local OMLX server

usage:
    omlx models [--json]
    omlx chat [--model ID] [--system TEXT] [--no-stream] [--json] <prompt...>
    omlx serve [--host HOST] [--port PORT]
    omlx config [--json] [--show-key]
    omlx --version | --help

configuration (first match wins):
    OMLX_BASE_URL, OMLX_API_KEY   explicit overrides
    OMLX_CONFIG                   config file (default ~/ai_suite/configs/omlx/env.json)
    OMLX_SETTINGS_PATH            OMLX settings (default ~/.omlx/settings.json)
";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match dispatch(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("omlx: {err}");
            ExitCode::from(1)
        }
    }
}

fn dispatch(args: &[String]) -> Result<(), String> {
    let command = match args.first() {
        Some(command) => command.as_str(),
        None => {
            print!("{USAGE}");
            return Err("missing subcommand".to_string());
        }
    };
    let rest = &args[1..];
    match command {
        "models" => models::run(rest),
        "chat" => chat::run(rest),
        "serve" => serve::run(rest),
        "config" => config_cmd::run(rest),
        "-h" | "--help" | "help" => {
            print!("{USAGE}");
            Ok(())
        }
        "-V" | "--version" | "version" => {
            println!("omlx {VERSION}");
            Ok(())
        }
        other => Err(format!("unknown subcommand {other:?}\n\n{USAGE}")),
    }
}
