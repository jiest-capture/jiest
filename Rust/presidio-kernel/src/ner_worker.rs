//! Private, length-prefixed IPC. Text never appears in arguments, files, or logs.
use crate::chinese::Span;
use crate::hanlp::Model;
use std::io::{self, Read, Write};
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

const MAX_FRAME: usize = 16 * 1024 * 1024;
const READY: &[u8] = b"JNER1";
const LOAD_TIMEOUT: Duration = Duration::from_secs(45);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

fn read_frame(reader: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut header = [0u8; 4];
    reader.read_exact(&mut header)?;
    let size = u32::from_le_bytes(header) as usize;
    if size > MAX_FRAME {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let mut bytes = vec![0; size];
    reader.read_exact(&mut bytes)?;
    Ok(bytes)
}

fn write_frame(writer: &mut impl Write, bytes: &[u8]) -> io::Result<()> {
    if bytes.len() > MAX_FRAME {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    writer.write_all(&(bytes.len() as u32).to_le_bytes())?;
    writer.write_all(bytes)?;
    writer.flush()
}

/// Entry point of the signed helper. The parent owns the other socket endpoint.
pub fn serve() -> io::Result<()> {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let [dir, runtime] = args.as_slice() else {
        return Err(io::ErrorKind::InvalidInput.into());
    };
    let mut model =
        Model::load(Path::new(dir), Path::new(runtime)).map_err(|_| io::ErrorKind::InvalidData)?;
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    output.write_all(READY)?;
    output.flush()?;
    loop {
        let frame = read_frame(&mut input)?;
        let text = std::str::from_utf8(&frame).map_err(|_| io::ErrorKind::InvalidData)?;
        let spans = model
            .predict(text)
            .map_err(|_| io::ErrorKind::InvalidData)?;
        write_frame(&mut output, &serde_json::to_vec(&spans)?)?;
    }
}

pub(crate) struct Worker {
    child: Child,
    socket: UnixStream,
}

impl Worker {
    pub fn load(executable: &Path, dir: &Path, runtime: &Path) -> io::Result<Self> {
        let (socket, child_socket) = UnixStream::pair()?;
        // First launch of a new signed helper can include system checks and Rosetta translation.
        socket.set_read_timeout(Some(LOAD_TIMEOUT))?;
        socket.set_write_timeout(Some(REQUEST_TIMEOUT))?;
        let child = Command::new(executable.canonicalize()?)
            .arg(dir.canonicalize()?)
            .arg(runtime.canonicalize()?)
            .env_clear()
            .stdin(OwnedFd::from(child_socket.try_clone()?))
            .stdout(OwnedFd::from(child_socket))
            .stderr(Stdio::null())
            .spawn()?;
        let mut worker = Self { child, socket };
        let mut header = [0u8; READY.len()];
        worker.socket.read_exact(&mut header)?;
        if header != READY {
            return Err(io::ErrorKind::InvalidData.into());
        }
        worker.socket.set_read_timeout(Some(REQUEST_TIMEOUT))?;
        Ok(worker)
    }

    pub fn pid(&self) -> i32 {
        self.child.id() as i32
    }

    pub fn predict(&mut self, text: &str) -> io::Result<Vec<Span>> {
        write_frame(&mut self.socket, text.as_bytes())?;
        Ok(serde_json::from_slice(&read_frame(&mut self.socket)?)?)
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn framed_transport_preserves_nuls_and_unicode_and_rejects_truncation() {
        let input = "😀\n\0联系人：张三";
        let mut bytes = Vec::new();
        write_frame(&mut bytes, input.as_bytes()).unwrap();
        assert_eq!(read_frame(&mut bytes.as_slice()).unwrap(), input.as_bytes());
        assert!(read_frame(&mut &bytes[..7]).is_err());
        assert!(read_frame(&mut [255u8; 4].as_slice()).is_err());
    }
}
