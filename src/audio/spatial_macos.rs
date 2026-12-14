//! Experimental AVFoundation output for the default Bluetooth route on Apple silicon.

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crossbeam_channel::{Receiver, RecvTimeoutError, Sender, bounded, unbounded};
use rodio::Source;

use super::Bridge;

// The native renderer queues up to 400 ms of PCM before the Bluetooth output.
pub(super) const LATENCY_MS: u32 = 400;
const PUMP_INTERVAL: Duration = Duration::from_millis(4);
const STALL_LIMIT: Duration = Duration::from_secs(5);

unsafe extern "C" {
    fn ytm_spatial_open(sample_rate: i32) -> *mut c_void;
    fn ytm_spatial_flush(handle: *mut c_void);
    fn ytm_spatial_capacity(handle: *mut c_void) -> i32;
    fn ytm_spatial_enqueue(handle: *mut c_void, samples: *const f32, frames: u32) -> bool;
    fn ytm_spatial_close(handle: *mut c_void);
}

// Native calls and audio production stay on the same worker. The notification handlers
// in Objective-C only flag changes so they cannot flush concurrently with an enqueue.
struct Renderer(NonNull<c_void>);

impl Renderer {
    fn new(rate: i32) -> Option<Self> {
        // The native object is retained for this thread until Drop.
        NonNull::new(unsafe { ytm_spatial_open(rate) }).map(Self)
    }

    fn flush(&self) {
        unsafe { ytm_spatial_flush(self.0.as_ptr()) }
    }

    fn capacity(&self) -> Result<usize, ()> {
        let frames = unsafe { ytm_spatial_capacity(self.0.as_ptr()) };
        usize::try_from(frames).map_err(|_| ())
    }

    fn enqueue(&self, stereo: &[f32]) -> Result<(), ()> {
        // Native code copies the interleaved stereo data before returning.
        let frames = (stereo.len() / 2) as u32;
        unsafe { ytm_spatial_enqueue(self.0.as_ptr(), stereo.as_ptr(), frames) }
            .then_some(())
            .ok_or(())
    }
}

impl Drop for Renderer {
    fn drop(&mut self) {
        unsafe { ytm_spatial_close(self.0.as_ptr()) }
    }
}

enum Command {
    Flush,
    Stop,
}

pub(super) struct SpatialSink {
    commands: Sender<Command>,
    worker: Option<JoinHandle<()>>,
}

impl SpatialSink {
    pub(super) fn open(
        source: Bridge,
        failed: Arc<AtomicBool>,
        report: impl Fn() + Send + 'static,
    ) -> Option<Self> {
        if source.channels().get() != 2 {
            return None;
        }
        let rate = i32::try_from(source.sample_rate().get()).ok()?;
        let (ready, started) = bounded(1);
        let (commands, inbox) = unbounded();
        let worker = thread::Builder::new().name("macos-spatial".into()).spawn(move || {
            let renderer = Renderer::new(rate);
            if ready.send(renderer.is_some()).is_err() {
                return;
            }
            let Some(renderer) = renderer else { return };
            let result = render(&renderer, source, inbox);
            drop(renderer);
            if result.is_err() {
                failed.store(true, Ordering::Release);
                report();
            }
        }).ok()?;
        if started.recv().ok() != Some(true) {
            let _ = worker.join();
            return None;
        }
        Some(Self { commands, worker: Some(worker) })
    }

    pub(super) fn flush(&self) {
        let _ = self.commands.send(Command::Flush);
    }
}

impl Drop for SpatialSink {
    fn drop(&mut self) {
        let _ = self.commands.send(Command::Stop);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn render(renderer: &Renderer, mut source: Bridge, inbox: Receiver<Command>) -> Result<(), ()> {
    let mut samples = Vec::new();
    let mut last_enqueue = Instant::now();
    loop {
        match inbox.recv_timeout(PUMP_INTERVAL) {
            Ok(Command::Stop) | Err(RecvTimeoutError::Disconnected) => return Ok(()),
            Ok(Command::Flush) => renderer.flush(),
            Err(RecvTimeoutError::Timeout) => {}
        }
        // Drain commands between chunks so a seek or shutdown doesn't wait behind
        // the prefill. Never pull PCM faster than the renderer's bounded lead.
        loop {
            match inbox.try_recv() {
                Ok(Command::Stop) | Err(crossbeam_channel::TryRecvError::Disconnected) => return Ok(()),
                Ok(Command::Flush) => {
                    renderer.flush();
                    continue;
                }
                Err(crossbeam_channel::TryRecvError::Empty) => {}
            }
            let frames = renderer.capacity()?;
            if frames == 0 {
                if last_enqueue.elapsed() > STALL_LIMIT {
                    log::warn!("audio: spatial renderer stopped accepting PCM");
                    return Err(());
                }
                break;
            }
            samples.clear();
            samples.extend(source.by_ref().take(frames * 2));
            if samples.len() != frames * 2 {
                return Err(());
            }
            renderer.enqueue(&samples)?;
            last_enqueue = Instant::now();
        }
    }
}
