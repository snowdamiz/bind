use super::*;
use serde_json::json;
use wire::{ArrayValue, KeyValueList, Value as Otlp};

fn any(value: Otlp) -> AnyValue {
    AnyValue { value: Some(value) }
}

fn attr(key: &str, value: Otlp) -> KeyValue {
    KeyValue {
        key: key.into(),
        value: Some(any(value)),
    }
}

fn text(value: &str) -> Otlp {
    Otlp::String(value.into())
}

fn encoded(message: impl Message) -> Bytes {
    message.encode_to_vec().into()
}

fn payload(records: impl IntoIterator<Item = LogRecord>) -> Vec<u8> {
    let scope = ScopeLogs {
        log_records: records.into_iter().map(encoded).collect(),
        ..Default::default()
    };
    export([ResourceLogs {
        scope_logs: vec![encoded(scope)],
        ..Default::default()
    }])
}

fn export(resources: impl IntoIterator<Item = ResourceLogs>) -> Vec<u8> {
    ExportLogsServiceRequest {
        resource_logs: resources.into_iter().map(encoded).collect(),
    }
    .encode_to_vec()
}

fn lines(input: &[u8]) -> Vec<Value> {
    let response = String::from_utf8(decode(input, 42, 17).unwrap()).unwrap();
    assert!(response.ends_with('\n'));
    response
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

fn report(accepted: usize, oversize: usize, timestamp: usize, severity: usize) -> Value {
    json!({
        "accepted": accepted,
        "rejected": {
            "oversize": oversize,
            "timestamp_out_of_range": timestamp,
            "severity_out_of_range": severity
        }
    })
}

#[test]
fn decodes_official_log_and_event_examples() {
    let result = lines(include_bytes!("../../tests/fixtures/otlp-logs.pb"));
    assert_eq!(
        result,
        vec![
            report(1, 0, 0, 0),
            json!({
                "project_id": 42, "service": "my.service", "env": "", "release": "",
                "observed_ts": 17, "ts": 1544712660300000000_i64, "severity": 10,
                "body": "Example log record",
                "trace_id": "5b8efff798038103d269b633813fc60c",
                "span_id": "eee19b7ec3c1b174",
                "attrs": {
                    "array.attribute": "[\"many\",\"values\"]",
                    "boolean.attribute": "true",
                    "double.attribute": "637.704",
                    "int.attribute": "10",
                    "map.attribute": "{\"some.map.key\":\"some value\"}",
                    "string.attribute": "some string",
                    "otlp.log.observed_time_unix_nano": "1544712660300000000",
                    "otlp.log.severity_text": "Information",
                    "otlp.scope.attributes": "{\"my.scope.attribute\":\"some scope attribute\"}",
                    "otlp.scope.name": "my.library",
                    "otlp.scope.version": "1.0.0"
                }
            })
        ]
    );

    let result = lines(include_bytes!("../../tests/fixtures/otlp-events.pb"));
    assert_eq!(result.len(), 2);
    assert_eq!(result[0], report(1, 0, 0, 0));
    assert_eq!(
        result[1]["body"],
        json!({
            "type": 0,
            "url": "https://www.guidgenerator.com/online-guid-generator.aspx",
            "referrer": "https://wwww.google.com",
            "title": "Free Online GUID Generator"
        })
    );
    assert_eq!(
        result[1]["attrs"]["otlp.log.event_name"],
        "browser.page_view"
    );
}

#[test]
fn preserves_context_without_promoting_payload_identity() {
    let body = Otlp::Map(KeyValueList {
        values: vec![attr(
            "array",
            Otlp::Array(ArrayValue {
                values: vec![
                    any(Otlp::Int(i64::MIN)),
                    any(Otlp::Bool(false)),
                    any(Otlp::Bytes(vec![0, 255])),
                    any(Otlp::Double(-1.25)),
                    any(Otlp::Double(f64::INFINITY)),
                    any(Otlp::Double(f64::NEG_INFINITY)),
                    any(Otlp::Double(f64::NAN)),
                    AnyValue::default(),
                    any(text("α\n\0")),
                ],
            }),
        )],
    });
    let record = LogRecord {
        observed_time_unix_nano: 999,
        attributes: vec![
            attr("project_id", Otlp::Int(999)),
            attr("observed_ts", Otlp::Int(999)),
            attr("common", Otlp::Bool(true)),
            attr("otlp.scope.name", text("collision")),
            attr(
                "otlp.log.attribute.otlp.scope.name",
                text("different collision"),
            ),
            attr("code.file.path", text("app.ts")),
            attr("code.line.number", Otlp::Int(8)),
            attr("code.column.number", Otlp::Int(2)),
            attr("code.function.name", text("process")),
            attr("binary", Otlp::Bytes(vec![255])),
        ],
        body: Some(any(body)),
        flags: 0xf000_0001,
        trace_id: vec![0; 16],
        span_id: vec![1; 7],
        ..Default::default()
    };
    let scope = ScopeLogs {
        scope: Some(wire::InstrumentationScope {
            name: "scope".into(),
            attributes: vec![attr("common", Otlp::Int(2))],
            ..Default::default()
        }),
        log_records: vec![encoded(record), encoded(LogRecord::default())],
        ..Default::default()
    };
    let resource = ResourceLogs {
        resource: Some(wire::Resource {
            attributes: vec![
                attr("service.name", text("checkout")),
                attr("service.version", text("r3")),
                attr("deployment.environment.name", text("prod")),
                attr("common", Otlp::Int(1)),
                attr("project_id", Otlp::Int(999)),
            ],
            dropped_attributes_count: 1,
        }),
        scope_logs: vec![encoded(scope)],
        ..Default::default()
    };
    let empty_scope = ScopeLogs {
        log_records: vec![Bytes::new()],
        ..Default::default()
    };
    let no_resource = ResourceLogs {
        scope_logs: vec![encoded(empty_scope)],
        ..Default::default()
    };
    let result = lines(&export([resource, no_resource]));
    assert_eq!(result[0], report(3, 0, 0, 0));
    assert_eq!(
        result[1],
        json!({
            "project_id": 42, "service": "checkout", "env": "prod", "release": "r3",
            "observed_ts": 17, "ts": 999, "severity": 0,
            "body": {"array": [i64::MIN, false, {"$otlp_bytes": "AP8="}, -1.25, "Infinity",
                "-Infinity", "NaN", null, "α\n\0"]},
            "callsite": {"file": "app.ts", "line": 8, "column": 2, "function": "process"},
            "attrs": {
                "binary": "{\"$otlp_bytes\":\"/w==\"}",
                "project_id": "999",
                "observed_ts": "999",
                "common": "true",
                "otlp.scope.name": "scope",
                "otlp.log.attribute.otlp.scope.name": "collision",
                "otlp.log.attribute.otlp.log.attribute.otlp.scope.name": "different collision",
                "otlp.scope.attributes": "{\"common\":2}",
                "otlp.resource.attributes": "{\"common\":1,\"project_id\":999}",
                "otlp.resource.dropped_attributes_count": "1",
                "otlp.log.trace_flags": "1",
                "otlp.log.observed_time_unix_nano": "999"
            }
        })
    );
    assert_eq!(result[2]["service"], "checkout");
    assert_eq!(result[3]["service"], "");
    assert_eq!(result[3]["attrs"], json!({}));
    assert_eq!(result[3]["ts"], 17);
    assert!(result[3].get("body").is_none());
}

#[test]
fn rejects_normalized_lines_over_64_kib_and_counts_invalid_records() {
    let record = |body: String| LogRecord {
        body: Some(any(Otlp::String(body))),
        ..Default::default()
    };
    let baseline = decode(&payload([record(String::new())]), 42, 17).unwrap();
    let baseline_len = baseline.split(|&c| c == b'\n').nth(1).unwrap().len();
    let exact = MAX_RECORD_BYTES - baseline_len;
    let result = lines(&payload([
        record("x".repeat(exact)),
        record("x".repeat(exact + 1)),
        record("\0".repeat(exact / 6 + 1)),
        LogRecord {
            severity_number: 25,
            ..Default::default()
        },
        LogRecord {
            time_unix_nano: u64::MAX,
            ..Default::default()
        },
        LogRecord {
            severity_number: 24,
            time_unix_nano: 301,
            observed_time_unix_nano: u64::MAX,
            body: Some(AnyValue::default()),
            ..Default::default()
        },
    ]));
    assert_eq!(result.len(), 3);
    assert_eq!(result[0], report(2, 2, 1, 1));
    assert_eq!(result[1]["body"].as_str().unwrap().len(), exact);
    assert_eq!(result[2]["severity"], 24);
    assert_eq!(result[2]["ts"], 301);
    assert_eq!(
        result[2]["attrs"]["otlp.log.observed_time_unix_nano"],
        u64::MAX.to_string()
    );
    assert_eq!(result[2].get("body"), Some(&Value::Null));
}

#[test]
fn rejects_malformed_nested_data_and_accepts_unknown_fields() {
    assert_eq!(lines(&[]), vec![report(0, 0, 0, 0)]);
    assert_eq!(lines(&[0x78, 0x01]), vec![report(0, 0, 0, 0)]);
    let valid = include_bytes!("../../tests/fixtures/otlp-logs.pb");
    for invalid in [&valid[..valid.len() - 1], &[0][..], &[0x0a, 0xff][..]] {
        assert_eq!(decode(invalid, 42, 17), Err("OTLP_DECODE_FAILED"));
    }
    for malformed_record in [
        Bytes::from_static(&[0x08, 0x01]), // Wrong wire type for fixed64 timestamp
        Bytes::from_static(&[0x1a, 0x01, 0xff]), // Invalid UTF-8
        Bytes::from_static(&[0x2a, 0x02, 0x0a, 0x05]), // Truncated body value
    ] {
        let scope = ScopeLogs {
            log_records: vec![Bytes::new(), malformed_record],
            ..Default::default()
        };
        let resource = ResourceLogs {
            scope_logs: vec![encoded(scope)],
            ..Default::default()
        };
        assert_eq!(
            decode(&export([resource]), 42, 17),
            Err("OTLP_DECODE_FAILED")
        );
    }
}

#[test]
fn bounds_batch_size_count_depth_and_output() {
    assert_eq!(
        decode(&vec![0; MAX_INPUT_BYTES + 1], 42, 17),
        Err("OTLP_INPUT_TOO_LARGE")
    );
    assert_eq!(decode(&[], 0, 17), Err("OTLP_INVALID_CONTEXT"));
    assert_eq!(
        decode(&[], i64::from(u32::MAX) + 1, 17),
        Err("OTLP_INVALID_CONTEXT")
    );
    assert_eq!(decode(&[], 42, -1), Err("OTLP_INVALID_CONTEXT"));

    let too_many = payload(std::iter::repeat_with(LogRecord::default).take(MAX_RECORDS + 1));
    assert_eq!(decode(&too_many, 42, 17), Err("OTLP_TOO_MANY_RECORDS"));
    let groups = export(std::iter::repeat_with(ResourceLogs::default).take(MAX_GROUPS + 1));
    assert_eq!(decode(&groups, 42, 17), Err("OTLP_TOO_MANY_GROUPS"));

    let mut body = AnyValue::default();
    for _ in 0..120 {
        body = any(Otlp::Array(ArrayValue { values: vec![body] }));
    }
    let too_deep = payload([LogRecord {
        body: Some(body),
        ..Default::default()
    }]);
    assert_eq!(decode(&too_deep, 42, 17), Err("OTLP_DECODE_FAILED"));

    let scope = ScopeLogs {
        log_records: vec![Bytes::new(); 256],
        ..Default::default()
    };
    let resource = ResourceLogs {
        resource: Some(wire::Resource {
            attributes: vec![attr("service.name", Otlp::String("x".repeat(40_000)))],
            ..Default::default()
        }),
        scope_logs: vec![encoded(scope)],
        ..Default::default()
    };
    let amplified = export([resource]);
    assert!(amplified.len() < MAX_INPUT_BYTES);
    assert_eq!(decode(&amplified, 42, 17), Err("OTLP_OUTPUT_TOO_LARGE"));
}

#[test]
fn json_and_protobuf_share_normalization() {
    let json = br#"{
      "resourceLogs": [{
        "resource": {"attributes": [
          {"key": "service.name", "value": {"stringValue": "fixture"}},
          {"key": "deployment.environment.name", "value": {"stringValue": "test"}}
        ]},
        "scopeLogs": [{
          "scope": {"name": "scope"},
          "logRecords": [
            {
              "timeUnixNano": "9007199254740993",
              "observedTimeUnixNano": 9007199254740995,
              "traceId": "5B8EFFF798038103D269B633813FC60C",
              "spanId": "EEE19B7EC3C1B174",
              "body": {"kvlistValue": {"values": [
                {"key": "wide", "value": {"intValue": "-9223372036854775808"}},
                {"key": "bytes", "value": {"bytesValue": "_w"}},
                {"key": "items", "value": {"arrayValue": {"values": [
                  {"boolValue": true}, {"doubleValue": "NaN"}
                ]}}}
              ]}},
              "attributes": null,
              "projectId": 99,
              "futureField": true
            },
            {"severityNumber": 25}
          ]
        }]
      }],
      "future": [{"name": "ignored"}]
    }"#;
    let expected = export([ResourceLogs {
        resource: Some(wire::Resource {
            attributes: vec![
                attr("service.name", text("fixture")),
                attr("deployment.environment.name", text("test")),
            ],
            ..Default::default()
        }),
        scope_logs: vec![encoded(ScopeLogs {
            scope: Some(wire::InstrumentationScope {
                name: "scope".into(),
                ..Default::default()
            }),
            log_records: vec![
                encoded(LogRecord {
                    time_unix_nano: 9_007_199_254_740_993,
                    observed_time_unix_nano: 9_007_199_254_740_995,
                    trace_id: vec![
                        0x5b, 0x8e, 0xff, 0xf7, 0x98, 0x03, 0x81, 0x03, 0xd2, 0x69, 0xb6, 0x33,
                        0x81, 0x3f, 0xc6, 0x0c,
                    ],
                    span_id: vec![0xee, 0xe1, 0x9b, 0x7e, 0xc3, 0xc1, 0xb1, 0x74],
                    body: Some(any(Otlp::Map(KeyValueList {
                        values: vec![
                            attr("wide", Otlp::Int(i64::MIN)),
                            attr("bytes", Otlp::Bytes(vec![255])),
                            attr(
                                "items",
                                Otlp::Array(ArrayValue {
                                    values: vec![
                                        any(Otlp::Bool(true)),
                                        any(Otlp::Double(f64::NAN)),
                                    ],
                                }),
                            ),
                        ],
                    }))),
                    ..Default::default()
                }),
                encoded(LogRecord {
                    severity_number: 25,
                    ..Default::default()
                }),
            ],
            ..Default::default()
        })],
        ..Default::default()
    }]);
    assert_eq!(decode_json(json, 42, 17), decode(&expected, 42, 17));
}

#[test]
fn json_rejects_invalid_types_and_multiple_any_values() {
    for entry in [
        json!([]),
        json!({"severityNumber": "SEVERITY_NUMBER_INFO"}),
        json!({"timeUnixNano": "18446744073709551616"}),
        json!({"body": {"stringValue": "text", "boolValue": true}}),
        json!({"body": {"bytesValue": "!!!"}}),
        json!({"traceId": "zz"}),
    ] {
        let request = json!({"resourceLogs": [{"scopeLogs": [{"logRecords": [entry]}]}]});
        assert_eq!(
            decode_json(&serde_json::to_vec(&request).unwrap(), 42, 17),
            Err("OTLP_DECODE_FAILED")
        );
    }
}

#[test]
fn serializes_otlp_protobuf_responses() {
    assert!(protobuf_response(200, 0, "").is_empty());
    let response = protobuf_response(200, 130, "invalid records");
    let partial = wire::ExportLogsServiceResponse::decode(response.as_slice())
        .unwrap()
        .partial_success
        .unwrap();
    assert_eq!(partial.rejected_log_records, 130);
    assert_eq!(partial.error_message, "invalid records");
    let error = protobuf_response(503, 0, "unavailable");
    assert_eq!(
        wire::Status::decode(error.as_slice()).unwrap().message,
        "unavailable"
    );
}
