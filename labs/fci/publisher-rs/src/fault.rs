/// Lab fault injection: exits with code 75 when `PUBLISHER_CRASH_AT` names this point and
/// `PUBLISHER_CRASH_TABLE` is unset or names this table.
pub fn hit(point: &str, table: &str) {
    let Ok(at) = std::env::var("PUBLISHER_CRASH_AT") else { return };
    if at != point {
        return;
    }
    if let Ok(t) = std::env::var("PUBLISHER_CRASH_TABLE") {
        if !t.is_empty() && !t.eq_ignore_ascii_case(table) {
            return;
        }
    }
    crate::warn!("fault.injected", "point": point, "table": table);
    std::process::exit(75);
}
