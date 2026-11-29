use crate::config::Config;
use anyhow::{anyhow, bail, Context, Result};
use arrow_odbc::arrow::array::{Array, ArrayRef, StringArray};
use arrow_odbc::arrow::compute::{cast, concat_batches};
use arrow_odbc::arrow::datatypes::{DataType, SchemaRef};
use arrow_odbc::arrow::record_batch::{RecordBatch, RecordBatchReader};
use arrow_odbc::odbc_api::{self, Connection, ConnectionOptions};
use arrow_odbc::OdbcReaderBuilder;

pub const ZERO_LSN: &str = "00000000000000000000";

pub struct Sql {
    conn: Connection<'static>,
    timeout: usize,
    max_text: usize,
    fetch_rows: usize,
}

impl Sql {
    pub fn connect(cfg: &Config) -> Result<Sql> {
        let env = odbc_api::environment().context("ODBC environment")?;
        let cs = cfg.connection_string()?;
        let conn = env
            .connect_with_connection_string(
                &cs,
                ConnectionOptions { login_timeout_sec: Some(cfg.source.login_timeout_s), packet_size: None },
            )
            .context("SQL connect failed")?;
        Ok(Sql {
            conn,
            timeout: cfg.source.query_timeout_s,
            max_text: cfg.publisher.max_text_bytes,
            fetch_rows: cfg.publisher.fetch_rows,
        })
    }

    /// Runs a query and returns the result schema with all record batches of the first result set.
    pub fn query(&self, sql: &str) -> Result<(SchemaRef, Vec<RecordBatch>)> {
        let cursor = self
            .conn
            .execute(sql, (), Some(self.timeout))
            .with_context(|| format!("SQL failed: {}", first_line(sql)))?
            .ok_or_else(|| anyhow!("statement returned no result set: {}", first_line(sql)))?;
        let mut b = OdbcReaderBuilder::new();
        b.with_max_num_rows_per_batch(self.fetch_rows)
            .with_max_text_size(self.max_text)
            .with_max_binary_size(self.max_text)
            .with_max_bytes_per_batch(256 << 20);
        let reader = b.build(cursor).context("cannot bind result set")?;
        let schema = reader.schema();
        let mut out = Vec::new();
        for batch in reader {
            out.push(batch.context("fetch failed")?);
        }
        Ok((schema, out))
    }

    /// Runs a query and concatenates the result into one batch.
    pub fn query_one(&self, sql: &str) -> Result<RecordBatch> {
        let (schema, batches) = self.query(sql)?;
        Ok(concat_batches(&schema, &batches)?)
    }

    /// Runs a query and returns every value as an optional string.
    pub fn rows(&self, sql: &str) -> Result<Vec<Vec<Option<String>>>> {
        let b = self.query_one(sql)?;
        string_rows(&b)
    }

    pub fn exec(&self, sql: &str) -> Result<()> {
        self.conn
            .execute(sql, (), Some(self.timeout))
            .with_context(|| format!("SQL failed: {}", first_line(sql)))?;
        Ok(())
    }

    pub fn scalar(&self, sql: &str) -> Result<Option<String>> {
        let r = self.rows(sql)?;
        Ok(r.into_iter().next().and_then(|row| row.into_iter().next()).flatten())
    }
}

fn first_line(sql: &str) -> String {
    sql.split_whitespace().take(12).collect::<Vec<_>>().join(" ")
}

pub fn string_rows(b: &RecordBatch) -> Result<Vec<Vec<Option<String>>>> {
    let cols: Vec<ArrayRef> = b
        .columns()
        .iter()
        .map(|c| cast(c, &DataType::Utf8))
        .collect::<std::result::Result<_, _>>()?;
    let cols: Vec<&StringArray> = cols.iter().map(|c| c.as_any().downcast_ref::<StringArray>().unwrap()).collect();
    Ok((0..b.num_rows())
        .map(|i| cols.iter().map(|c| if c.is_null(i) { None } else { Some(c.value(i).to_string()) }).collect())
        .collect())
}

pub fn qi(name: &str) -> String {
    format!("[{}]", name.replace(']', "]]"))
}

pub fn qs(s: &str) -> String {
    format!("N'{}'", s.replace('\'', "''"))
}

/// Validates a 20-digit hexadecimal LSN and returns it uppercase.
pub fn lsn(v: Option<String>, what: &str) -> Result<String> {
    let v = v.ok_or_else(|| anyhow!("{what}: NULL LSN"))?.trim().to_uppercase();
    if v.len() != 20 || !v.chars().all(|c| c.is_ascii_hexdigit()) {
        bail!("{what}: invalid LSN {v}");
    }
    Ok(v)
}

#[derive(Debug, Clone)]
pub struct Column {
    pub name: String,
    pub type_name: String,
    pub max_length: i32,
    pub precision: i32,
    pub scale: i32,
    pub nullable: bool,
}

#[derive(Debug, Clone)]
pub struct Instance {
    pub capture_instance: String,
    pub schema: String,
    pub table: String,
    pub ct_object_id: i64,
    pub start_lsn: String,
}

#[derive(Debug, Clone)]
pub struct TableMeta {
    pub inst: Instance,
    pub columns: Vec<Column>,
    pub keys: Vec<String>,
    pub ddl_count: i64,
}

impl TableMeta {
    pub fn full_name(&self) -> String {
        format!("{}.{}", self.inst.schema, self.inst.table)
    }

    /// Stable description of capture instance, columns, types and keys.
    pub fn signature(&self) -> String {
        let cols: Vec<String> = self
            .columns
            .iter()
            .map(|c| format!("{}:{}({},{},{})", c.name, c.type_name, c.max_length, c.precision, c.scale))
            .collect();
        format!("{}|{}|{}", self.inst.capture_instance, cols.join(","), self.keys.join(","))
    }

    pub fn key_columns(&self) -> Vec<&Column> {
        self.keys.iter().filter_map(|k| self.columns.iter().find(|c| &c.name == k)).collect()
    }

    /// Reasons that make the table unpublishable.
    pub fn problems(&self) -> Vec<String> {
        let mut p = Vec::new();
        if self.keys.is_empty() {
            p.push("capture instance has no unique index columns".to_string());
        }
        for k in &self.keys {
            match self.columns.iter().find(|c| &c.name == k) {
                None => p.push(format!("key column {k} is not captured")),
                Some(c) => {
                    if c.nullable {
                        p.push(format!("key column {k} is nullable"));
                    }
                    if !key_type_supported(&c.type_name) {
                        p.push(format!("key column {k} has unsupported key type {}", c.type_name));
                    }
                }
            }
        }
        p
    }
}

pub fn list_instances(sql: &Sql) -> Result<Vec<Instance>> {
    let rows = sql.rows(
        "SELECT ct.capture_instance, OBJECT_SCHEMA_NAME(ct.source_object_id) AS s, OBJECT_NAME(ct.source_object_id) AS t, \
         CONVERT(bigint, ct.object_id) AS oid, CONVERT(char(20), ct.start_lsn, 2) AS start_lsn \
         FROM cdc.change_tables AS ct ORDER BY s, t, ct.create_date",
    )?;
    rows.into_iter()
        .map(|r| {
            Ok(Instance {
                capture_instance: r[0].clone().context("capture_instance")?,
                schema: r[1].clone().context("source schema not visible; check permissions")?,
                table: r[2].clone().context("source table not visible; check permissions")?,
                ct_object_id: r[3].clone().context("object_id")?.parse()?,
                start_lsn: r[4].clone().unwrap_or_default(),
            })
        })
        .collect()
}

pub fn load_meta(sql: &Sql, inst: &Instance) -> Result<TableMeta> {
    let ci = qs(&inst.capture_instance);
    let cols = sql.rows(&format!(
        "SELECT cc.column_name, \
         CASE WHEN tp.is_user_defined = 1 AND tp.is_assembly_type = 0 THEN TYPE_NAME(c.system_type_id) ELSE tp.name END AS type_name, \
         CONVERT(int, c.max_length) AS ml, CONVERT(int, c.precision) AS pr, CONVERT(int, c.scale) AS sc, CONVERT(int, c.is_nullable) AS nl \
         FROM cdc.captured_columns AS cc \
         JOIN cdc.change_tables AS ct ON ct.object_id = cc.object_id \
         JOIN sys.columns AS c ON c.object_id = ct.source_object_id AND c.name = cc.column_name \
         JOIN sys.types AS tp ON tp.user_type_id = c.user_type_id \
         WHERE ct.capture_instance = {ci} ORDER BY cc.column_ordinal"
    ))?;
    let columns = cols
        .into_iter()
        .map(|r| {
            let n = |i: usize| -> Result<i32> { Ok(r[i].clone().unwrap_or_default().parse()?) };
            Ok(Column {
                name: r[0].clone().context("column_name")?,
                type_name: r[1].clone().context("type_name")?.to_lowercase(),
                max_length: n(2)?,
                precision: n(3)?,
                scale: n(4)?,
                nullable: n(5)? != 0,
            })
        })
        .collect::<Result<Vec<_>>>()?;
    if columns.is_empty() {
        bail!("no captured columns visible for {}", inst.capture_instance);
    }
    let keys = sql
        .rows(&format!(
            "SELECT ic.column_name FROM cdc.index_columns AS ic \
             JOIN cdc.change_tables AS ct ON ct.object_id = ic.object_id \
             WHERE ct.capture_instance = {ci} ORDER BY ic.index_ordinal"
        ))?
        .into_iter()
        .filter_map(|r| r[0].clone())
        .collect();
    let ddl_count = ddl_count(sql, inst.ct_object_id)?;
    Ok(TableMeta { inst: inst.clone(), columns, keys, ddl_count })
}

pub fn ddl_count(sql: &Sql, ct_object_id: i64) -> Result<i64> {
    Ok(sql
        .scalar(&format!("SELECT CONVERT(bigint, COUNT(*)) FROM cdc.ddl_history WHERE object_id = {ct_object_id}"))?
        .unwrap_or_default()
        .parse()?)
}

/// SELECT-list expression that maps a SQL Server column to an Arrow-friendly type.
pub fn projection(c: &Column) -> String {
    let n = qi(&c.name);
    let e = match c.type_name.as_str() {
        "uniqueidentifier" => format!("CONVERT(char(36), {n})"),
        "xml" => format!("CONVERT(nvarchar(max), {n})"),
        "hierarchyid" => format!("{n}.ToString()"),
        "geometry" | "geography" => format!("{n}.STAsText()"),
        "sql_variant" => format!("CONVERT(nvarchar(4000), {n})"),
        "datetimeoffset" => format!("CONVERT(datetime2(7), SWITCHOFFSET({n}, '+00:00'))"),
        "time" => format!("CONVERT(varchar(16), {n})"),
        "timestamp" | "rowversion" => format!("CONVERT(binary(8), {n})"),
        "tinyint" => format!("CONVERT(smallint, {n})"),
        "money" | "smallmoney" => format!("CONVERT(decimal(19,4), {n})"),
        "text" => format!("CONVERT(varchar(max), {n})"),
        "ntext" => format!("CONVERT(nvarchar(max), {n})"),
        "image" => format!("CONVERT(varbinary(max), {n})"),
        _ => n.clone(),
    };
    format!("{e} AS {n}")
}

fn key_type_supported(t: &str) -> bool {
    !matches!(
        t,
        "xml" | "geometry" | "geography" | "hierarchyid" | "sql_variant" | "text" | "ntext" | "image" | "timestamp" | "rowversion"
    )
}

/// Full declared type, used to rebuild key literals.
pub fn decl_type(c: &Column) -> String {
    let len = |l: i32| if l < 0 { "max".to_string() } else { l.to_string() };
    match c.type_name.as_str() {
        "varchar" | "char" | "binary" | "varbinary" => format!("{}({})", c.type_name, len(c.max_length)),
        "nvarchar" | "nchar" => format!("{}({})", c.type_name, if c.max_length < 0 { "max".into() } else { (c.max_length / 2).to_string() }),
        "decimal" | "numeric" => format!("{}({},{})", c.type_name, c.precision, c.scale),
        "datetime2" | "time" | "datetimeoffset" => format!("{}({})", c.type_name, c.scale),
        t => t.to_string(),
    }
}

/// CONVERT style that round-trips the type through nvarchar without loss.
pub fn key_style(c: &Column) -> Option<i32> {
    match c.type_name.as_str() {
        "datetime" | "datetime2" | "smalldatetime" | "date" | "time" | "datetimeoffset" => Some(121),
        "binary" | "varbinary" => Some(1),
        "float" | "real" => Some(3),
        "money" | "smallmoney" => Some(2),
        _ => None,
    }
}

/// Expression that reads a key value as text for the snapshot keyset.
pub fn key_text(c: &Column, alias: &str) -> String {
    match key_style(c) {
        Some(s) => format!("CONVERT(nvarchar(4000), {}, {s}) AS {}", qi(&c.name), qi(alias)),
        None => format!("CONVERT(nvarchar(4000), {}) AS {}", qi(&c.name), qi(alias)),
    }
}

fn key_literal(c: &Column, v: &str) -> String {
    match key_style(c) {
        Some(s) => format!("CONVERT({}, {}, {s})", decl_type(c), qs(v)),
        None => format!("CONVERT({}, {})", decl_type(c), qs(v)),
    }
}

/// Lexicographic predicate selecting keys strictly greater than `last`.
pub fn keyset_predicate(keys: &[&Column], last: &[String]) -> String {
    let mut ors = Vec::new();
    for i in 0..keys.len() {
        let mut ands: Vec<String> =
            (0..i).map(|j| format!("{} = {}", qi(&keys[j].name), key_literal(keys[j], &last[j]))).collect();
        ands.push(format!("{} > {}", qi(&keys[i].name), key_literal(keys[i], &last[i])));
        ors.push(format!("({})", ands.join(" AND ")));
    }
    ors.join(" OR ")
}

pub fn physical_node(sql: &Sql) -> Result<String> {
    Ok(sql
        .scalar("SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ComputerNamePhysicalNetBIOS'))")?
        .unwrap_or_default())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn col(name: &str, t: &str, ml: i32, p: i32, s: i32) -> Column {
        Column { name: name.into(), type_name: t.into(), max_length: ml, precision: p, scale: s, nullable: false }
    }

    #[test]
    fn keyset_predicate_is_lexicographic() {
        let a = col("A", "int", 4, 10, 0);
        let b = col("B", "datetime2", 8, 27, 3);
        let p = keyset_predicate(&[&a, &b], &["5".into(), "2024-01-01 10:00:00.123".into()]);
        assert_eq!(
            p,
            "([A] > CONVERT(int, N'5')) OR ([A] = CONVERT(int, N'5') AND [B] > CONVERT(datetime2(3), N'2024-01-01 10:00:00.123', 121))"
        );
    }

    #[test]
    fn quoting_and_types() {
        assert_eq!(qi("a]b"), "[a]]b]");
        assert_eq!(qs("o'k"), "N'o''k'");
        assert_eq!(decl_type(&col("n", "nvarchar", 40, 0, 0)), "nvarchar(20)");
        assert_eq!(decl_type(&col("v", "varbinary", -1, 0, 0)), "varbinary(max)");
        assert_eq!(projection(&col("g", "uniqueidentifier", 16, 0, 0)), "CONVERT(char(36), [g]) AS [g]");
        assert!(lsn(Some("0000002a000001f00003".into()), "x").unwrap().starts_with("0000002A"));
        assert!(lsn(Some("xyz".into()), "x").is_err());
    }
}
