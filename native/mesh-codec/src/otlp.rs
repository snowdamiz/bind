mod json;
mod wire;

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::io::{self, Write};

use base64::prelude::{Engine as _, BASE64_STANDARD};
use prost::{bytes::Bytes, Message};
use serde::Serialize;
use serde_json::{Map, Number, Value};

use wire::{AnyValue, ExportLogsServiceRequest, KeyValue, LogRecord, ResourceLogs, ScopeLogs};

const MAX_INPUT_BYTES: usize = 1 << 20;
const MAX_OUTPUT_BYTES: usize = 8 << 20;
const MAX_RECORD_BYTES: usize = 64 << 10;
const MAX_RECORDS: usize = 4096;
const MAX_GROUPS: usize = 4096;
const ENCODE_FAILED: &str = "OTLP_ENCODE_FAILED";

type Attributes<'a> = BTreeMap<String, Cow<'a, str>>;

#[derive(Default)]
struct Resource {
    service: String,
    env: String,
    release: String,
    attrs: Attributes<'static>,
}

#[derive(Serialize)]
struct CallSite {
    file: String,
    line: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    column: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    function: Option<String>,
}

#[derive(Serialize)]
struct Record<'a> {
    project_id: i64,
    env: &'a str,
    service: &'a str,
    release: &'a str,
    ts: i64,
    observed_ts: i64,
    severity: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    body: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    callsite: Option<CallSite>,
    attrs: Attributes<'a>,
    #[serde(skip_serializing_if = "Option::is_none")]
    trace_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    span_id: Option<String>,
}

#[derive(Default, Serialize)]
struct Rejected {
    oversize: usize,
    timestamp_out_of_range: usize,
    severity_out_of_range: usize,
}

#[derive(Default, Serialize)]
struct Report {
    accepted: usize,
    rejected: Rejected,
}

#[derive(Default)]
struct Line {
    bytes: Vec<u8>,
    oversize: bool,
}

impl Write for Line {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.len() > MAX_RECORD_BYTES - self.bytes.len() {
            self.oversize = true;
            return Err(io::ErrorKind::FileTooLarge.into());
        }
        self.bytes.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[derive(Default)]
struct Batch {
    ndjson: Vec<u8>,
    line: Line,
    report: Report,
    groups: usize,
    records: usize,
}

impl Batch {
    fn count_groups(&mut self, count: usize) -> Result<(), &'static str> {
        self.groups += count;
        if self.groups > MAX_GROUPS {
            return Err("OTLP_TOO_MANY_GROUPS");
        }
        Ok(())
    }

    fn count_records(&mut self, count: usize) -> Result<(), &'static str> {
        self.records += count;
        if self.records > MAX_RECORDS {
            return Err("OTLP_TOO_MANY_RECORDS");
        }
        Ok(())
    }

    fn push_log(
        &mut self,
        log: LogRecord,
        resource: &Resource,
        scope: &Attributes<'_>,
        project_id: i64,
        received_at_ns: i64,
    ) -> Result<(), &'static str> {
        if !(0..=24).contains(&log.severity_number) {
            self.report.rejected.severity_out_of_range += 1;
            return Ok(());
        }
        let ts = match (log.time_unix_nano, log.observed_time_unix_nano) {
            (0, 0) => Ok(received_at_ns),
            (0, observed) => i64::try_from(observed),
            (event, _) => i64::try_from(event),
        };
        let Ok(ts) = ts else {
            self.report.rejected.timestamp_out_of_range += 1;
            return Ok(());
        };
        let attrs = resource.attrs.iter().chain(scope.iter());
        self.push(normalize(
            log,
            resource,
            attrs,
            project_id,
            received_at_ns,
            ts,
        ))
    }

    fn push(&mut self, record: Record<'_>) -> Result<(), &'static str> {
        self.line.bytes.clear();
        self.line.oversize = false;
        if serde_json::to_writer(&mut self.line, &record).is_err() {
            if self.line.oversize {
                self.report.rejected.oversize += 1;
                return Ok(());
            }
            return Err(ENCODE_FAILED);
        }
        if self.ndjson.len() + self.line.bytes.len() + 1 > MAX_OUTPUT_BYTES {
            return Err("OTLP_OUTPUT_TOO_LARGE");
        }
        self.ndjson.extend_from_slice(&self.line.bytes);
        self.ndjson.push(b'\n');
        self.report.accepted += 1;
        Ok(())
    }

    fn finish(mut self) -> Result<Vec<u8>, &'static str> {
        let mut header = serde_json::to_vec(&self.report).map_err(|_| ENCODE_FAILED)?;
        header.push(b'\n');
        self.ndjson.splice(..0, header);
        Ok(self.ndjson)
    }
}

fn decode_message<T: Message + Default>(input: Bytes) -> Result<T, &'static str> {
    T::decode(input).map_err(|_| "OTLP_DECODE_FAILED")
}

pub(super) fn decode(
    input: &[u8],
    project_id: i64,
    received_at_ns: i64,
) -> Result<Vec<u8>, &'static str> {
    validate_context(input, project_id, received_at_ns)?;
    let request: ExportLogsServiceRequest = decode_message(Bytes::copy_from_slice(input))?;
    let mut batch = Batch::default();
    batch.count_groups(request.resource_logs.len())?;
    for encoded in request.resource_logs {
        let resource_logs: ResourceLogs = decode_message(encoded)?;
        batch.count_groups(resource_logs.scope_logs.len())?;
        let resource = resource_context(resource_logs.resource, resource_logs.schema_url);
        for encoded in resource_logs.scope_logs {
            let scope_logs: ScopeLogs = decode_message(encoded)?;
            batch.count_records(scope_logs.log_records.len())?;
            let scope = scope_attributes(scope_logs.scope, scope_logs.schema_url);
            for encoded in scope_logs.log_records {
                batch.push_log(
                    decode_message(encoded)?,
                    &resource,
                    &scope,
                    project_id,
                    received_at_ns,
                )?;
            }
        }
    }
    batch.finish()
}

pub(super) fn decode_json(
    input: &[u8],
    project_id: i64,
    received_at_ns: i64,
) -> Result<Vec<u8>, &'static str> {
    validate_context(input, project_id, received_at_ns)?;
    json::decode(input, project_id, received_at_ns)
}

fn validate_context(
    input: &[u8],
    project_id: i64,
    received_at_ns: i64,
) -> Result<(), &'static str> {
    if project_id <= 0 || project_id > i64::from(u32::MAX) || received_at_ns < 0 {
        return Err("OTLP_INVALID_CONTEXT");
    }
    if input.len() > MAX_INPUT_BYTES {
        return Err("OTLP_INPUT_TOO_LARGE");
    }

    Ok(())
}

pub(super) fn protobuf_response(status: i64, rejected: i64, message: &str) -> Vec<u8> {
    if status == 200 {
        let partial_success = (rejected > 0).then(|| wire::ExportLogsPartialSuccess {
            rejected_log_records: rejected,
            error_message: message.into(),
        });
        wire::ExportLogsServiceResponse { partial_success }.encode_to_vec()
    } else {
        wire::Status {
            message: message.into(),
        }
        .encode_to_vec()
    }
}

fn resource_context(resource: Option<wire::Resource>, schema_url: String) -> Resource {
    let resource = resource.unwrap_or_default();
    let mut values = json_attributes(resource.attributes);
    let mut context = Resource {
        service: take_string(&mut values, "service.name").unwrap_or_default(),
        env: take_string(&mut values, "deployment.environment.name").unwrap_or_default(),
        release: take_string(&mut values, "service.version").unwrap_or_default(),
        attrs: BTreeMap::new(),
    };
    insert_text(&mut context.attrs, "otlp.resource.schema_url", schema_url);
    insert_count(
        &mut context.attrs,
        "otlp.resource.dropped_attributes_count",
        resource.dropped_attributes_count,
    );
    if !values.is_empty() {
        context.attrs.insert(
            "otlp.resource.attributes".into(),
            Value::Object(values).to_string().into(),
        );
    }
    context
}

fn scope_attributes(
    scope: Option<wire::InstrumentationScope>,
    schema_url: String,
) -> Attributes<'static> {
    let scope = scope.unwrap_or_default();
    let mut attrs = BTreeMap::new();
    insert_text(&mut attrs, "otlp.scope.name", scope.name);
    insert_text(&mut attrs, "otlp.scope.version", scope.version);
    insert_text(&mut attrs, "otlp.scope.schema_url", schema_url);
    insert_count(
        &mut attrs,
        "otlp.scope.dropped_attributes_count",
        scope.dropped_attributes_count,
    );
    if !scope.attributes.is_empty() {
        attrs.insert(
            "otlp.scope.attributes".into(),
            Value::Object(json_attributes(scope.attributes))
                .to_string()
                .into(),
        );
    }
    attrs
}

fn normalize<'a>(
    log: LogRecord,
    resource: &'a Resource,
    inherited: impl Iterator<Item = (&'a String, &'a Cow<'a, str>)>,
    project_id: i64,
    observed_ts: i64,
    ts: i64,
) -> Record<'a> {
    let mut values = json_attributes(log.attributes);
    let callsite = take_callsite(&mut values);
    let mut attrs: Attributes = values
        .into_iter()
        .map(|(key, value)| {
            let key = if key.starts_with("otlp.") {
                format!("otlp.log.attribute.{key}")
            } else {
                key
            };
            let text = match value {
                Value::String(text) => text,
                value => value.to_string(),
            };
            (key, Cow::Owned(text))
        })
        .collect();
    attrs.extend(inherited.map(|(key, value)| (key.clone(), Cow::Borrowed(value.as_ref()))));
    insert_text(&mut attrs, "otlp.log.severity_text", log.severity_text);
    insert_text(&mut attrs, "otlp.log.event_name", log.event_name);
    insert_count(
        &mut attrs,
        "otlp.log.dropped_attributes_count",
        log.dropped_attributes_count,
    );
    insert_count(&mut attrs, "otlp.log.trace_flags", log.flags & 0xff);
    if log.observed_time_unix_nano != 0 {
        attrs.insert(
            "otlp.log.observed_time_unix_nano".into(),
            log.observed_time_unix_nano.to_string().into(),
        );
    }
    Record {
        project_id,
        env: &resource.env,
        service: &resource.service,
        release: &resource.release,
        ts,
        observed_ts,
        severity: log.severity_number,
        body: log.body.map(|body| json_value(Some(body))),
        callsite,
        attrs,
        trace_id: trace_hex(&log.trace_id, 16),
        span_id: trace_hex(&log.span_id, 8),
    }
}

fn insert_text(attrs: &mut Attributes<'_>, key: &str, value: String) {
    if !value.is_empty() {
        attrs.insert(key.into(), value.into());
    }
}

fn insert_count(attrs: &mut Attributes<'_>, key: &str, value: u32) {
    if value != 0 {
        attrs.insert(key.into(), value.to_string().into());
    }
}

fn take_string(values: &mut Map<String, Value>, key: &str) -> Option<String> {
    let Value::String(text) = values.get_mut(key)? else {
        return None;
    };
    let text = std::mem::take(text);
    values.remove(key);
    Some(text)
}

fn take_callsite(values: &mut Map<String, Value>) -> Option<CallSite> {
    let line = values
        .get("code.line.number")?
        .as_i64()
        .filter(|&line| line > 0)?;
    let file = take_string(values, "code.file.path")?;
    values.remove("code.line.number");
    let column = values
        .get("code.column.number")
        .and_then(Value::as_i64)
        .filter(|&column| column > 0);
    if column.is_some() {
        values.remove("code.column.number");
    }
    let function = take_string(values, "code.function.name");
    Some(CallSite {
        file,
        line,
        column,
        function,
    })
}

fn trace_hex(bytes: &[u8], width: usize) -> Option<String> {
    if bytes.len() != width || bytes.iter().all(|&byte| byte == 0) {
        return None;
    }
    const HEX: &[u8] = b"0123456789abcdef";
    let mut text = String::with_capacity(width * 2);
    for &byte in bytes {
        text.push(HEX[(byte >> 4) as usize] as char);
        text.push(HEX[(byte & 0xf) as usize] as char);
    }
    Some(text)
}

fn json_attributes(values: Vec<KeyValue>) -> Map<String, Value> {
    values
        .into_iter()
        .map(|pair| (pair.key, json_value(pair.value)))
        .collect()
}

fn json_value(value: Option<AnyValue>) -> Value {
    use wire::Value as Otlp;
    match value.and_then(|value| value.value) {
        None => Value::Null,
        Some(Otlp::String(text)) => Value::String(text),
        Some(Otlp::Bool(value)) => Value::Bool(value),
        Some(Otlp::Int(value)) => Value::Number(value.into()),
        Some(Otlp::Double(value)) => match Number::from_f64(value) {
            Some(number) => Value::Number(number),
            None if value.is_nan() => Value::String("NaN".into()),
            None if value.is_sign_negative() => Value::String("-Infinity".into()),
            None => Value::String("Infinity".into()),
        },
        Some(Otlp::Array(array)) => Value::Array(
            array
                .values
                .into_iter()
                .map(|value| json_value(Some(value)))
                .collect(),
        ),
        Some(Otlp::Map(map)) => Value::Object(json_attributes(map.values)),
        Some(Otlp::Bytes(bytes)) => {
            serde_json::json!({"$otlp_bytes": BASE64_STANDARD.encode(bytes)})
        }
    }
}

#[cfg(test)]
mod tests;
