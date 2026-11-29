use anyhow::{bail, ensure, Context, Result};
use arrow_odbc::arrow::array::{Array, ArrayRef, Int32Array, Int64Array, StringArray, UInt32Array};
use arrow_odbc::arrow::compute::{cast, take};
use arrow_odbc::arrow::datatypes::{DataType, Field, Schema, TimeUnit};
use arrow_odbc::arrow::record_batch::RecordBatch;
use arrow_odbc::arrow::row::{RowConverter, SortField};
use parquet::arrow::arrow_reader::ParquetRecordBatchReaderBuilder;
use parquet::arrow::ArrowWriter;
use parquet::basic::Compression;
use parquet::file::metadata::KeyValue;
use parquet::file::properties::WriterProperties;
use std::sync::Arc;

pub const MARKER: &str = "__rowMarker__";
pub const INSERT: i32 = 0;
pub const UPDATE: i32 = 1;
pub const DELETE: i32 = 2;
pub const UPSERT: i32 = 4;

/// Marks a condition that must stop the table instead of being retried.
#[derive(Debug)]
pub struct Fatal(pub String);

impl std::fmt::Display for Fatal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Fatal {}

pub fn fatal(msg: impl Into<String>) -> anyhow::Error {
    anyhow::Error::new(Fatal(msg.into()))
}

pub fn is_fatal(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<Fatal>().is_some())
}

fn col<'a>(b: &'a RecordBatch, name: &str) -> Result<&'a ArrayRef> {
    b.column_by_name(name).with_context(|| format!("column {name} missing from result"))
}

fn strings(b: &RecordBatch, name: &str) -> Result<StringArray> {
    let a = cast(col(b, name)?, &DataType::Utf8)?;
    Ok(a.as_any().downcast_ref::<StringArray>().unwrap().clone())
}

fn ints(b: &RecordBatch, name: &str) -> Result<Int64Array> {
    let a = cast(col(b, name)?, &DataType::Int64)?;
    Ok(a.as_any().downcast_ref::<Int64Array>().unwrap().clone())
}

/// Converts ordered CDC change-table rows into (row index, marker) pairs.
///
/// Rows must be sorted by LSN, command id, seqval and operation. Within one command, deletes are
/// emitted before writes so a statement that moves several keys never collides with itself.
pub fn change_plan(raw: &RecordBatch, keys: &[String], insert_marker: i32) -> Result<Vec<(u32, i32)>> {
    let n = raw.num_rows();
    let lsn = strings(raw, "__lsn")?;
    let cmd = ints(raw, "__cmd")?;
    let seq = strings(raw, "__seq")?;
    let op = ints(raw, "__op")?;
    let key_arrays: Vec<ArrayRef> = keys.iter().map(|k| col(raw, k).cloned()).collect::<Result<_>>()?;
    let conv = RowConverter::new(key_arrays.iter().map(|a| SortField::new(a.data_type().clone())).collect())?;
    let krows = conv.convert_columns(&key_arrays)?;
    let mut plan = Vec::with_capacity(n);
    let mut i = 0;
    while i < n {
        let mut j = i;
        while j < n && lsn.value(j) == lsn.value(i) && cmd.value(j) == cmd.value(i) {
            j += 1;
        }
        let (mut dels, mut writes) = (Vec::new(), Vec::new());
        let mut a = i;
        while a < j {
            let mut b = a;
            while b < j && seq.value(b) == seq.value(a) {
                b += 1;
            }
            let ops: Vec<i64> = (a..b).map(|r| op.value(r)).collect();
            if ops == [3, 4] {
                if krows.row(a) == krows.row(a + 1) {
                    writes.push((a as u32 + 1, UPDATE));
                } else {
                    dels.push((a as u32, DELETE));
                    writes.push((a as u32 + 1, insert_marker));
                }
            } else if ops.iter().all(|o| *o == 1 || *o == 2) {
                for r in a..b {
                    if op.value(r) == 1 {
                        dels.push((r as u32, DELETE));
                    } else {
                        writes.push((r as u32, insert_marker));
                    }
                }
            } else {
                return Err(fatal(format!(
                    "unexpected CDC image sequence {ops:?} at LSN {} seqval {}",
                    lsn.value(a),
                    seq.value(a)
                )));
            }
            a = b;
        }
        plan.extend(dels);
        plan.extend(writes);
        i = j;
    }
    Ok(plan)
}

/// Target Arrow type for a source column.
fn target_type(t: &DataType) -> DataType {
    match t {
        DataType::Timestamp(_, _) => DataType::Timestamp(TimeUnit::Microsecond, Some("UTC".into())),
        DataType::Utf8View | DataType::LargeUtf8 => DataType::Utf8,
        DataType::BinaryView | DataType::LargeBinary => DataType::Binary,
        DataType::Int8 | DataType::UInt8 => DataType::Int16,
        other => other.clone(),
    }
}

/// Selects data columns in order, casts them to the published types and makes every field nullable.
pub fn normalize(b: &RecordBatch, columns: &[String]) -> Result<(Vec<Field>, Vec<ArrayRef>)> {
    let mut fields = Vec::with_capacity(columns.len() + 1);
    let mut arrays = Vec::with_capacity(columns.len() + 1);
    for name in columns {
        let a = col(b, name)?;
        let t = target_type(a.data_type());
        let a = if &t == a.data_type() { a.clone() } else { cast(a, &t)? };
        fields.push(Field::new(name, t, true));
        arrays.push(a);
    }
    Ok((fields, arrays))
}

/// Builds the published batch for snapshot rows (no marker column).
pub fn snapshot_batch(b: &RecordBatch, columns: &[String]) -> Result<RecordBatch> {
    let (fields, arrays) = normalize(b, columns)?;
    Ok(RecordBatch::try_new(Arc::new(Schema::new(fields)), arrays)?)
}

/// Builds the published batch for CDC rows, with `__rowMarker__` as the last column.
pub fn change_batch(raw: &RecordBatch, columns: &[String], plan: &[(u32, i32)]) -> Result<RecordBatch> {
    let (mut fields, arrays) = normalize(raw, columns)?;
    let idx = UInt32Array::from(plan.iter().map(|p| p.0).collect::<Vec<_>>());
    let mut out: Vec<ArrayRef> = arrays.iter().map(|a| take(a.as_ref(), &idx, None)).collect::<std::result::Result<_, _>>()?;
    out.push(Arc::new(Int32Array::from(plan.iter().map(|p| p.1).collect::<Vec<_>>())));
    fields.push(Field::new(MARKER, DataType::Int32, true));
    Ok(RecordBatch::try_new(Arc::new(Schema::new(fields)), out)?)
}

/// Writes a Snappy Parquet file and validates it by reading the footer and row count back.
pub fn encode(batch: &RecordBatch, meta: &[(&str, String)]) -> Result<Vec<u8>> {
    let kv = meta.iter().map(|(k, v)| KeyValue::new(k.to_string(), v.clone())).collect();
    let props = WriterProperties::builder()
        .set_compression(Compression::SNAPPY)
        .set_key_value_metadata(Some(kv))
        .build();
    let mut buf = Vec::new();
    {
        let mut w = ArrowWriter::try_new(&mut buf, batch.schema(), Some(props))?;
        w.write(batch)?;
        w.close()?;
    }
    ensure!(!buf.is_empty(), "empty Parquet buffer");
    let check = ParquetRecordBatchReaderBuilder::try_new(bytes::Bytes::from(buf.clone()))?;
    let rows = check.metadata().file_metadata().num_rows();
    if rows as usize != batch.num_rows() {
        bail!("Parquet read-back returned {rows} rows, expected {}", batch.num_rows());
    }
    Ok(buf)
}

#[cfg(test)]
mod tests {
    use super::*;
    use arrow_odbc::arrow::array::TimestampNanosecondArray;

    fn raw(rows: &[(&str, i32, &str, i32, i32, &str)]) -> RecordBatch {
        let schema = Arc::new(Schema::new(vec![
            Field::new("__lsn", DataType::Utf8, false),
            Field::new("__cmd", DataType::Int32, false),
            Field::new("__seq", DataType::Utf8, false),
            Field::new("__op", DataType::Int32, false),
            Field::new("Id", DataType::Int32, false),
            Field::new("Status", DataType::Utf8, true),
        ]));
        RecordBatch::try_new(
            schema,
            vec![
                Arc::new(StringArray::from(rows.iter().map(|r| r.0).collect::<Vec<_>>())),
                Arc::new(Int32Array::from(rows.iter().map(|r| r.1).collect::<Vec<_>>())),
                Arc::new(StringArray::from(rows.iter().map(|r| r.2).collect::<Vec<_>>())),
                Arc::new(Int32Array::from(rows.iter().map(|r| r.3).collect::<Vec<_>>())),
                Arc::new(Int32Array::from(rows.iter().map(|r| r.4).collect::<Vec<_>>())),
                Arc::new(StringArray::from(rows.iter().map(|r| r.5).collect::<Vec<_>>())),
            ],
        )
        .unwrap()
    }

    #[test]
    fn markers_for_insert_update_delete_and_key_change() {
        let b = raw(&[
            ("A", 1, "s1", 2, 10, "new"),
            ("A", 2, "s2", 3, 10, "new"),
            ("A", 2, "s2", 4, 10, "paid"),
            ("B", 1, "s3", 3, 10, "paid"),
            ("B", 1, "s3", 4, 11, "paid"),
            ("C", 1, "s4", 1, 11, "paid"),
        ]);
        let keys = vec!["Id".to_string()];
        assert_eq!(
            change_plan(&b, &keys, INSERT).unwrap(),
            vec![(0, INSERT), (2, UPDATE), (3, DELETE), (4, INSERT), (5, DELETE)]
        );
        assert_eq!(change_plan(&b, &keys, UPSERT).unwrap()[0], (0, UPSERT));
    }

    #[test]
    fn deletes_precede_writes_within_a_command() {
        // One statement that swaps keys 1 and 2, captured as delete/insert pairs.
        let b = raw(&[
            ("A", 1, "s1", 1, 1, "x"),
            ("A", 1, "s1", 2, 2, "x"),
            ("A", 1, "s2", 1, 2, "y"),
            ("A", 1, "s2", 2, 1, "y"),
        ]);
        let plan = change_plan(&b, &["Id".to_string()], INSERT).unwrap();
        assert_eq!(plan, vec![(0, DELETE), (2, DELETE), (1, INSERT), (3, INSERT)]);
    }

    #[test]
    fn unexpected_images_are_fatal() {
        let b = raw(&[("A", 1, "s1", 4, 1, "x")]);
        let e = change_plan(&b, &["Id".to_string()], INSERT).unwrap_err();
        assert!(is_fatal(&e));
    }

    #[test]
    fn change_batch_round_trips_through_parquet() {
        let b = raw(&[("A", 1, "s1", 2, 10, "new"), ("B", 1, "s2", 1, 11, "old")]);
        let plan = change_plan(&b, &["Id".to_string()], INSERT).unwrap();
        let out = change_batch(&b, &["Id".to_string(), "Status".to_string()], &plan).unwrap();
        assert_eq!(out.schema().fields().last().unwrap().name(), MARKER);
        let bytes = encode(&out, &[("publisher.seq", "7".into())]).unwrap();
        let r = ParquetRecordBatchReaderBuilder::try_new(bytes::Bytes::from(bytes)).unwrap();
        let kv = r.metadata().file_metadata().key_value_metadata().unwrap();
        assert!(kv.iter().any(|k| k.key == "publisher.seq" && k.value.as_deref() == Some("7")));
        let back: Vec<RecordBatch> = r.build().unwrap().map(|b| b.unwrap()).collect();
        assert_eq!(back[0].num_rows(), 2);
    }

    #[test]
    fn timestamps_become_utc_microseconds() {
        let schema = Arc::new(Schema::new(vec![Field::new("T", DataType::Timestamp(TimeUnit::Nanosecond, None), false)]));
        let b = RecordBatch::try_new(schema, vec![Arc::new(TimestampNanosecondArray::from(vec![1_500_000_000_123_456_789]))]).unwrap();
        let out = snapshot_batch(&b, &["T".to_string()]).unwrap();
        assert_eq!(out.schema().field(0).data_type(), &DataType::Timestamp(TimeUnit::Microsecond, Some("UTC".into())));
        assert!(out.schema().field(0).is_nullable());
    }
}
