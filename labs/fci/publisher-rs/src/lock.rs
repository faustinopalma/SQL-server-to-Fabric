use anyhow::{Context, Result};
use std::fs::{File, OpenOptions};
use std::path::Path;

/// Exclusive lock on a file in the state directory; released when dropped or when the process ends.
pub struct LocalLock {
    _file: File,
}

impl LocalLock {
    pub fn acquire(dir: &Path) -> Result<LocalLock> {
        std::fs::create_dir_all(dir)?;
        let path = dir.join("publisher.lock");
        let mut o = OpenOptions::new();
        o.read(true).write(true).create(true).truncate(false);
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            o.share_mode(0);
        }
        let file = o.open(&path).with_context(|| {
            format!("cannot lock {}; another publisher process uses this state directory", path.display())
        })?;
        Ok(LocalLock { _file: file })
    }
}

/// SQL statement that takes a session-owned exclusive application lock without waiting.
pub fn applock_sql(resource: &str) -> String {
    format!(
        "SET NOCOUNT ON; DECLARE @r int; EXEC @r = sp_getapplock @Resource = {}, @LockMode = 'Exclusive', \
         @LockOwner = 'Session', @LockTimeout = 0; SELECT @r AS r;",
        crate::sql::qs(resource)
    )
}

pub fn applock_check_sql(resource: &str) -> String {
    format!("SELECT APPLOCK_MODE('public', {}, 'Session') AS m", crate::sql::qs(resource))
}
