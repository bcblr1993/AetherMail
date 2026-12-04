use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use aethermail_types::{CoreError, CoreResult};
use rusqlite::{Connection, OptionalExtension, params};

use crate::schema::map_sqlite_err;

const ZSTD_COMPRESSION_LEVEL: i32 = 3;

/// Computes the sharded disk path for a BLAKE3 hex digest under `blobs_dir`.
pub fn blob_path(blobs_dir: &Path, blake3_hash: &str) -> CoreResult<PathBuf> {
    if blake3_hash.len() < 4 || !blake3_hash.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(CoreError::Validation(format!(
            "invalid blake3 hash: {blake3_hash}"
        )));
    }
    let shard = &blake3_hash[0..2];
    Ok(blobs_dir.join(shard).join(format!("{blake3_hash}.zst")))
}

/// Stores compressed bytes in content-addressed Zstd + BLAKE3 storage, incrementing ref_count on duplicates.
pub fn store_blob(conn: &Connection, blobs_dir: &Path, bytes: &[u8]) -> CoreResult<String> {
    let hash = blake3::hash(bytes).to_hex().to_string();
    let path = blob_path(blobs_dir, &hash)?;
    let raw_size = bytes.len() as i64;

    let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;
    let existing: Option<(i64, i64)> = tx
        .query_row(
            "SELECT ref_count, physical_size FROM blobs WHERE blake3_hash = ?1",
            [&hash],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(map_sqlite_err)?;

    if let Some((_ref_count, _phys)) = existing {
        if !path.exists() {
            write_zstd_atomic(&path, bytes)?;
        }
        tx.execute(
            "UPDATE blobs SET ref_count = ref_count + 1 WHERE blake3_hash = ?1",
            [&hash],
        )
        .map_err(map_sqlite_err)?;
    } else {
        let physical_size = write_zstd_atomic(&path, bytes)? as i64;
        let now_ms = chrono::Utc::now().timestamp_millis();
        tx.execute(
            "INSERT INTO blobs (blake3_hash, raw_size, physical_size, ref_count, created_at_ms)
             VALUES (?1, ?2, ?3, 1, ?4)",
            params![hash, raw_size, physical_size, now_ms],
        )
        .map_err(map_sqlite_err)?;
    }
    tx.commit().map_err(map_sqlite_err)?;
    Ok(hash)
}

fn write_zstd_atomic(dest: &Path, bytes: &[u8]) -> CoreResult<usize> {
    let parent = dest
        .parent()
        .ok_or_else(|| CoreError::Storage("blob path missing parent".into()))?;
    fs::create_dir_all(parent).map_err(|e| CoreError::Storage(e.to_string()))?;

    let compressed =
        zstd::encode_all(bytes, ZSTD_COMPRESSION_LEVEL).map_err(|e| CoreError::Storage(e.to_string()))?;
    let physical_len = compressed.len();

    let tmp_name = format!(
        ".tmp-{}-{}.zst",
        uuid::Uuid::new_v4(),
        dest.file_name().and_then(|s| s.to_str()).unwrap_or("blob")
    );
    let tmp_path = parent.join(tmp_name);
    {
        let mut file = fs::File::create(&tmp_path).map_err(|e| CoreError::Storage(e.to_string()))?;
        file.write_all(&compressed)
            .map_err(|e| CoreError::Storage(e.to_string()))?;
        file.sync_all()
            .map_err(|e| CoreError::Storage(e.to_string()))?;
    }
    fs::rename(&tmp_path, dest).map_err(|e| CoreError::Storage(e.to_string()))?;
    Ok(physical_len)
}

/// Loads and decompresses a blob if its reference count is positive.
pub fn load_blob(conn: &Connection, blobs_dir: &Path, blake3_hash: &str) -> CoreResult<Vec<u8>> {
    let path = blob_path(blobs_dir, blake3_hash)?;
    let ref_count: Option<i64> = conn
        .query_row(
            "SELECT ref_count FROM blobs WHERE blake3_hash = ?1",
            [blake3_hash],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;

    match ref_count {
        Some(count) if count > 0 => {}
        _ => {
            return Err(CoreError::NotFound(format!(
                "blob `{blake3_hash}` not found"
            )));
        }
    }

    let compressed = fs::read(&path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            CoreError::NotFound(format!("blob file `{blake3_hash}` missing"))
        } else {
            CoreError::Storage(e.to_string())
        }
    })?;
    let decompressed = zstd::decode_all(compressed.as_slice())
        .map_err(|e| CoreError::Storage(format!("zstd decode failed: {e}")))?;

    let actual_hash = blake3::hash(&decompressed).to_hex().to_string();
    if actual_hash != blake3_hash {
        return Err(CoreError::Storage(format!(
            "blob integrity mismatch: expected {blake3_hash}, got {actual_hash}"
        )));
    }
    Ok(decompressed)
}

/// Returns the current reference count for a blob, if tracked.
pub fn blob_ref_count(conn: &Connection, blake3_hash: &str) -> CoreResult<Option<u64>> {
    let count: Option<i64> = conn
        .query_row(
            "SELECT ref_count FROM blobs WHERE blake3_hash = ?1",
            [blake3_hash],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;
    Ok(count.map(|c| c.max(0) as u64))
}

/// Returns true when a blob has positive reference count and exists on disk.
pub fn blob_exists(conn: &Connection, blobs_dir: &Path, blake3_hash: &str) -> CoreResult<bool> {
    let path = blob_path(blobs_dir, blake3_hash)?;
    let count = blob_ref_count(conn, blake3_hash)?.unwrap_or(0);
    Ok(count > 0 && path.exists())
}

/// Decrements a blob's reference count (down to 0) and returns the remaining reference count.
pub fn release_blob(conn: &Connection, blake3_hash: &str) -> CoreResult<u64> {
    let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;
    let current: Option<i64> = tx
        .query_row(
            "SELECT ref_count FROM blobs WHERE blake3_hash = ?1",
            [blake3_hash],
            |row| row.get(0),
        )
        .optional()
        .map_err(map_sqlite_err)?;

    let Some(count) = current else {
        return Err(CoreError::NotFound(format!(
            "blob `{blake3_hash}` not found"
        )));
    };
    let next = (count - 1).max(0);
    tx.execute(
        "UPDATE blobs SET ref_count = ?2 WHERE blake3_hash = ?1",
        params![blake3_hash, next],
    )
    .map_err(map_sqlite_err)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(next as u64)
}

/// Decrements blob reference count if the blob exists (no-op for untracked synthetic hashes).
pub fn decrement_blob_if_exists(conn: &Connection, blake3_hash: &str) -> CoreResult<()> {
    conn.execute(
        "UPDATE blobs SET ref_count = MAX(ref_count - 1, 0) WHERE blake3_hash = ?1",
        [blake3_hash],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

/// Deletes all blobs with `ref_count <= 0` from SQLite and disk, returning the pruned count.
pub fn prune_blobs(conn: &Connection, blobs_dir: &Path) -> CoreResult<u64> {
    let hashes: Vec<String> = {
        let mut stmt = conn
            .prepare("SELECT blake3_hash FROM blobs WHERE ref_count <= 0")
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| row.get(0))
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(map_sqlite_err)?
    };

    if hashes.is_empty() {
        return Ok(0);
    }

    let tx = conn.unchecked_transaction().map_err(map_sqlite_err)?;
    for hash in &hashes {
        tx.execute("DELETE FROM blobs WHERE blake3_hash = ?1", [hash])
            .map_err(map_sqlite_err)?;
    }
    tx.commit().map_err(map_sqlite_err)?;

    for hash in &hashes {
        if let Ok(path) = blob_path(blobs_dir, hash) {
            let _ = fs::remove_file(path);
        }
    }
    Ok(hashes.len() as u64)
}
