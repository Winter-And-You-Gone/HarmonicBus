//! 装配层 CLI（总指挥维护）。完整收发流程第 2 期接入，当前为骨架。

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("receiver") => {
            eprintln!(
                "receiver：等待第 1 期引擎接入（hb_net::CTRL_PORT={}）",
                hb_net::CTRL_PORT
            );
            std::process::exit(2);
        }
        Some("sender") => {
            eprintln!("sender：等待第 1 期引擎接入（--peer <接收端IP>）");
            std::process::exit(2);
        }
        _ => {
            println!(
                "HarmonicBus host v{}（骨架）\n用法：hb_host receiver | sender [--peer IP] [--name N] [--list-devices]",
                env!("CARGO_PKG_VERSION")
            );
        }
    }
}
