use std::str::FromStr;

use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};
use base64::Engine as _;
use serde::de::DeserializeOwned;
use serde_json::{Map, Value};

use super::{resource_context, scope_attributes, wire, Batch};

const INVALID: &str = "OTLP_DECODE_FAILED";
type Fields = Map<String, Value>;
type Parsed<T> = Result<T, &'static str>;

pub(super) fn decode(input: &[u8], project_id: i64, received_at_ns: i64) -> Parsed<Vec<u8>> {
    let mut request = object(serde_json::from_slice(input).map_err(|_| INVALID)?)?;
    let resources = array(&mut request, "resourceLogs")?;
    let mut batch = Batch::default();
    batch.count_groups(resources.len())?;
    for value in resources {
        let mut group = object(value)?;
        let scopes = array(&mut group, "scopeLogs")?;
        batch.count_groups(scopes.len())?;
        let resource = resource_context(
            optional(&mut group, "resource", resource)?,
            scalar(&mut group, "schemaUrl")?,
        );
        for value in scopes {
            let mut group = object(value)?;
            let records = array(&mut group, "logRecords")?;
            batch.count_records(records.len())?;
            let scope = scope_attributes(
                optional(&mut group, "scope", scope)?,
                scalar(&mut group, "schemaUrl")?,
            );
            for value in records {
                batch.push_log(log(value)?, &resource, &scope, project_id, received_at_ns)?;
            }
        }
    }
    batch.finish()
}

fn object(value: Value) -> Parsed<Fields> {
    match value {
        Value::Object(fields) => Ok(fields),
        _ => Err(INVALID),
    }
}

fn array(fields: &mut Fields, name: &str) -> Parsed<Vec<Value>> {
    scalar(fields, name)
}

fn optional<T>(
    fields: &mut Fields,
    name: &str,
    parse: impl FnOnce(Value) -> Parsed<T>,
) -> Parsed<Option<T>> {
    fields
        .remove(name)
        .filter(|value| !value.is_null())
        .map(parse)
        .transpose()
}

fn scalar<T: DeserializeOwned + Default>(fields: &mut Fields, name: &str) -> Parsed<T> {
    Ok(optional(fields, name, |value| {
        serde_json::from_value(value).map_err(|_| INVALID)
    })?
    .unwrap_or_default())
}

fn integer<T: FromStr>(value: Value) -> Parsed<T> {
    match value {
        Value::String(value) => value.parse().map_err(|_| INVALID),
        Value::Number(value) => value.to_string().parse().map_err(|_| INVALID),
        _ => Err(INVALID),
    }
}

fn scalar_integer<T: FromStr + Default>(fields: &mut Fields, name: &str) -> Parsed<T> {
    Ok(optional(fields, name, integer)?.unwrap_or_default())
}

fn resource(value: Value) -> Parsed<wire::Resource> {
    let mut fields = object(value)?;
    Ok(wire::Resource {
        attributes: attributes(&mut fields, "attributes")?,
        dropped_attributes_count: scalar_integer(&mut fields, "droppedAttributesCount")?,
    })
}

fn scope(value: Value) -> Parsed<wire::InstrumentationScope> {
    let mut fields = object(value)?;
    Ok(wire::InstrumentationScope {
        name: scalar(&mut fields, "name")?,
        version: scalar(&mut fields, "version")?,
        attributes: attributes(&mut fields, "attributes")?,
        dropped_attributes_count: scalar_integer(&mut fields, "droppedAttributesCount")?,
    })
}

fn log(value: Value) -> Parsed<wire::LogRecord> {
    let mut fields = object(value)?;
    Ok(wire::LogRecord {
        time_unix_nano: scalar_integer(&mut fields, "timeUnixNano")?,
        observed_time_unix_nano: scalar_integer(&mut fields, "observedTimeUnixNano")?,
        severity_number: scalar(&mut fields, "severityNumber")?,
        severity_text: scalar(&mut fields, "severityText")?,
        body: optional(&mut fields, "body", any_value)?,
        attributes: attributes(&mut fields, "attributes")?,
        dropped_attributes_count: scalar_integer(&mut fields, "droppedAttributesCount")?,
        flags: scalar_integer(&mut fields, "flags")?,
        trace_id: hex(&scalar::<String>(&mut fields, "traceId")?)?,
        span_id: hex(&scalar::<String>(&mut fields, "spanId")?)?,
        event_name: scalar(&mut fields, "eventName")?,
    })
}

fn hex(text: &str) -> Parsed<Vec<u8>> {
    let mut pairs = text.as_bytes().chunks_exact(2);
    if !pairs.remainder().is_empty() {
        return Err(INVALID);
    }
    pairs
        .by_ref()
        .map(|pair| {
            let high = char::from(pair[0]).to_digit(16).ok_or(INVALID)?;
            let low = char::from(pair[1]).to_digit(16).ok_or(INVALID)?;
            Ok((high * 16 + low) as u8)
        })
        .collect()
}

fn attributes(fields: &mut Fields, name: &str) -> Parsed<Vec<wire::KeyValue>> {
    array(fields, name)?
        .into_iter()
        .map(|value| {
            let mut fields = object(value)?;
            Ok(wire::KeyValue {
                key: scalar(&mut fields, "key")?,
                value: optional(&mut fields, "value", any_value)?,
            })
        })
        .collect()
}

fn any_value(value: Value) -> Parsed<wire::AnyValue> {
    use wire::Value as Any;
    let fields = object(value)?;
    let mut value = None;
    for (key, item) in fields {
        if item.is_null() {
            continue;
        }
        let item = match key.as_str() {
            "stringValue" => Any::String(serde_json::from_value(item).map_err(|_| INVALID)?),
            "boolValue" => Any::Bool(serde_json::from_value(item).map_err(|_| INVALID)?),
            "intValue" => Any::Int(integer(item)?),
            "doubleValue" => Any::Double(double(item)?),
            "bytesValue" => Any::Bytes(bytes(item)?),
            "arrayValue" => Any::Array(wire::ArrayValue {
                values: array(&mut object(item)?, "values")?
                    .into_iter()
                    .map(any_value)
                    .collect::<Parsed<_>>()?,
            }),
            "kvlistValue" => Any::Map(wire::KeyValueList {
                values: attributes(&mut object(item)?, "values")?,
            }),
            _ => continue,
        };
        if value.replace(item).is_some() {
            return Err(INVALID);
        }
    }
    Ok(wire::AnyValue { value })
}

fn double(value: Value) -> Parsed<f64> {
    match value {
        Value::String(text) if text == "Infinity" => Ok(f64::INFINITY),
        Value::String(text) if text == "-Infinity" => Ok(f64::NEG_INFINITY),
        Value::String(text) if text == "NaN" => Ok(f64::NAN),
        Value::String(text) => text
            .parse::<f64>()
            .ok()
            .filter(|value| value.is_finite())
            .ok_or(INVALID),
        Value::Number(number) => number.as_f64().ok_or(INVALID),
        _ => Err(INVALID),
    }
}

fn bytes(value: Value) -> Parsed<Vec<u8>> {
    let text = value.as_str().ok_or(INVALID)?;
    for engine in [STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD] {
        if let Ok(decoded) = engine.decode(text) {
            return Ok(decoded);
        }
    }
    Err(INVALID)
}
