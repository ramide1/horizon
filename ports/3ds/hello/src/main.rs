use ctru::prelude::*;

fn main() {
    let apt = Apt::new().unwrap();
    let mut hid = Hid::new().unwrap();
    let gfx = Gfx::new().unwrap();
    let _console = Console::new(gfx.top_screen.borrow_mut());

    println!("Horizon 3DS port probe");
    println!("Toolchain: rustc armv6k-nintendo-3ds + cargo-3ds");
    println!("The game itself does not run on 3DS yet;");
    println!("see ports/3ds/README.md for the blockers.");

    // sd:/horizon layout, mirroring the R36S port folder: the prepared
    // game payload is sd:/horizon/assets.zip (make-assets-zip.sh output)
    // and user config lives in sd:/horizon/config/.
    let assets = std::path::Path::new("/horizon/assets.zip");
    match std::fs::metadata(assets) {
        Ok(meta) => println!("assets.zip: found ({} bytes)", meta.len()),
        Err(_) => println!("assets.zip: MISSING at /horizon/assets.zip"),
    }
    match std::fs::create_dir_all("/horizon/config") {
        Ok(()) => println!("config dir ready: /horizon/config"),
        Err(e) => println!("config dir unavailable: {e}"),
    }
    println!("\x1b[29;16HPress Start to exit");

    while apt.main_loop() {
        gfx.wait_for_vblank();

        hid.scan_input();
        if hid.keys_down().contains(KeyPad::START) {
            break;
        }
    }
}
