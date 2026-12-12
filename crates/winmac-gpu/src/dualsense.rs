//! The Apple GameController side of the native Metal bridge, entry 24.
//! No controller framework object or pointer crosses Wine's ABI.

/// Matches wm_dualsense in tools/metal/bridge/dualsense.h. The bridge assigns
/// a new nonzero connection on each attach, so stale feedback is harmless.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct Sample {
    op: u64,
    pub connection: u64,
    pub packet: u64,
    pub buttons: u64,
    pub sticks: [f64; 4],
    pub triggers: [f64; 2],
    motors: [u64; 4],
}

const _: () = assert!(size_of::<Sample>() == 112);

#[cfg(windows)]
fn call(mut sample: Sample) -> Option<Sample> {
    crate::metal::made()?
        .dualsense(&mut sample)
        .then_some(sample)
}

/// Never initialize the GPU from an input thread.
#[cfg(windows)]
pub fn poll() -> Option<Sample> {
    call(Sample::default()).filter(|s| s.connection != 0)
}

#[cfg(windows)]
pub fn feedback(connection: u64, levels: [u16; 4]) {
    let _ = call(Sample {
        op: 1,
        connection,
        motors: levels.map(u64::from),
        ..Sample::default()
    });
}

#[cfg(windows)]
pub fn stop() {
    let _ = call(Sample {
        op: 2,
        ..Sample::default()
    });
}
