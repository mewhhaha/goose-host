import std;
import os;
import host;

fn main() {
    let listener = host::listen();
    let wake = host::wakeup();
    let _ = host::notify(wake.handle);
    let s = host::wait(listener.handle, false, wake.handle, host::now()+1000000000);
    print(s.code);
    let _ = host::close(listener.handle);
    let _ = host::close(wake.handle);
}
