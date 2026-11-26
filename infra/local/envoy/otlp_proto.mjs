// Minimal zero-dependency OpenTelemetry OTLP v1 Logs protobuf wire codec and
// gRPC Length-Prefixed-Message framing helpers for the T1.3.3 Envoy bridge fixture.
//
// Wire schema matches official opentelemetry-proto v1:
// - opentelemetry.proto.collector.logs.v1.ExportLogsServiceRequest
// - opentelemetry.proto.collector.logs.v1.ExportLogsServiceResponse
// - opentelemetry.proto.collector.logs.v1.ExportLogsPartialSuccess
// - opentelemetry.proto.logs.v1.{ResourceLogs, ScopeLogs, LogRecord}
// - opentelemetry.proto.resource.v1.Resource
// - opentelemetry.proto.common.v1.{InstrumentationScope, KeyValue, AnyValue}

export const OTLP_LOGS_GRPC_PATH =
	"/opentelemetry.proto.collector.logs.v1.LogsService/Export";

const WIRE_VARINT = 0;
const WIRE_FIXED64 = 1;
const WIRE_LEN = 2;
const WIRE_FIXED32 = 5;

function encodeVarint(value) {
	let v = BigInt(value);
	if (v < 0n) {
		v = BigInt.asUintN(64, v);
	}
	const out = [];
	while (v >= 0x80n) {
		out.push(Number((v & 0x7fn) | 0x80n));
		v >>= 7n;
	}
	out.push(Number(v));
	return Buffer.from(out);
}

function decodeVarint(buf, offset) {
	let result = 0n;
	let shift = 0n;
	let pos = offset;
	while (pos < buf.length) {
		const byte = buf[pos++];
		result |= BigInt(byte & 0x7f) << shift;
		if ((byte & 0x80) === 0) {
			return { value: result, offset: pos };
		}
		shift += 7n;
		if (shift > 63n) {
			throw new Error("Protobuf varint overflow");
		}
	}
	throw new Error("Truncated protobuf varint");
}

function encodeTag(fieldNumber, wireType) {
	return encodeVarint((BigInt(fieldNumber) << 3n) | BigInt(wireType));
}

function encodeLengthDelimited(fieldNumber, payload) {
	const bytes = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, "utf8");
	return Buffer.concat([encodeTag(fieldNumber, WIRE_LEN), encodeVarint(bytes.length), bytes]);
}

function encodeFixed64(fieldNumber, value) {
	const buf = Buffer.alloc(8);
	buf.writeBigUInt64LE(BigInt(value), 0);
	return Buffer.concat([encodeTag(fieldNumber, WIRE_FIXED64), buf]);
}

function encodeVarintField(fieldNumber, value) {
	return Buffer.concat([encodeTag(fieldNumber, WIRE_VARINT), encodeVarint(value)]);
}

function iterateFields(buf, onField) {
	let pos = 0;
	while (pos < buf.length) {
		const tag = decodeVarint(buf, pos);
		pos = tag.offset;
		const fieldNumber = Number(tag.value >> 3n);
		const wireType = Number(tag.value & 7n);
		if (fieldNumber <= 0) {
			throw new Error(`Invalid protobuf field number: ${fieldNumber}`);
		}
		if (wireType === WIRE_VARINT) {
			const v = decodeVarint(buf, pos);
			pos = v.offset;
			onField(fieldNumber, wireType, v.value);
		} else if (wireType === WIRE_FIXED64) {
			if (pos + 8 > buf.length) throw new Error("Truncated protobuf fixed64");
			const v = buf.readBigUInt64LE(pos);
			pos += 8;
			onField(fieldNumber, wireType, v);
		} else if (wireType === WIRE_LEN) {
			const len = decodeVarint(buf, pos);
			pos = len.offset;
			const byteLen = Number(len.value);
			if (pos + byteLen > buf.length) {
				throw new Error("Truncated protobuf length-delimited field");
			}
			const slice = buf.subarray(pos, pos + byteLen);
			pos += byteLen;
			onField(fieldNumber, wireType, slice);
		} else if (wireType === WIRE_FIXED32) {
			if (pos + 4 > buf.length) throw new Error("Truncated protobuf fixed32");
			const v = buf.readUInt32LE(pos);
			pos += 4;
			onField(fieldNumber, wireType, v);
		} else {
			throw new Error(`Unsupported protobuf wire type: ${wireType}`);
		}
	}
}

function encodeAnyValue(value) {
	if (typeof value === "string") {
		return encodeLengthDelimited(1, Buffer.from(value, "utf8"));
	}
	if (typeof value === "boolean") {
		return encodeVarintField(2, value ? 1 : 0);
	}
	if (typeof value === "number" || typeof value === "bigint") {
		return encodeVarintField(3, BigInt(value));
	}
	throw new Error(`Unsupported AnyValue type: ${typeof value}`);
}

function decodeAnyValue(buf) {
	let value = undefined;
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			value = data.toString("utf8");
		} else if (field === 2 && wireType === WIRE_VARINT) {
			value = data !== 0n;
		} else if (field === 3 && wireType === WIRE_VARINT) {
			value = BigInt.asIntN(64, data);
		}
	});
	return value;
}

function encodeKeyValue(key, value) {
	return Buffer.concat([
		encodeLengthDelimited(1, Buffer.from(key, "utf8")),
		encodeLengthDelimited(2, encodeAnyValue(value)),
	]);
}

function decodeKeyValue(buf) {
	let key = "";
	let value = undefined;
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			key = data.toString("utf8");
		} else if (field === 2 && wireType === WIRE_LEN) {
			value = decodeAnyValue(data);
		}
	});
	return { key, value };
}

function encodeResource(resource) {
	const parts = [];
	for (const [k, v] of Object.entries(resource?.attributes ?? {})) {
		parts.push(encodeLengthDelimited(1, encodeKeyValue(k, v)));
	}
	return Buffer.concat(parts);
}

function decodeResource(buf) {
	const attributes = {};
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			const kv = decodeKeyValue(data);
			attributes[kv.key] = kv.value;
		}
	});
	return { attributes };
}

function encodeInstrumentationScope(scope) {
	const parts = [];
	if (scope?.name) parts.push(encodeLengthDelimited(1, scope.name));
	if (scope?.version) parts.push(encodeLengthDelimited(2, scope.version));
	return Buffer.concat(parts);
}

function decodeInstrumentationScope(buf) {
	const scope = { name: "", version: "" };
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) scope.name = data.toString("utf8");
		else if (field === 2 && wireType === WIRE_LEN) scope.version = data.toString("utf8");
	});
	return scope;
}

function encodeLogRecord(rec) {
	const parts = [];
	if (rec.timeUnixNano !== undefined) {
		parts.push(encodeFixed64(1, rec.timeUnixNano));
	}
	if (rec.severityNumber !== undefined) {
		parts.push(encodeVarintField(2, rec.severityNumber));
	}
	if (rec.severityText !== undefined) {
		parts.push(encodeLengthDelimited(3, rec.severityText));
	}
	if (rec.body !== undefined) {
		parts.push(encodeLengthDelimited(5, encodeAnyValue(rec.body)));
	}
	for (const [k, v] of Object.entries(rec.attributes ?? {})) {
		parts.push(encodeLengthDelimited(6, encodeKeyValue(k, v)));
	}
	if (rec.traceId) {
		parts.push(encodeLengthDelimited(9, Buffer.from(rec.traceId, "hex")));
	}
	if (rec.spanId) {
		parts.push(encodeLengthDelimited(10, Buffer.from(rec.spanId, "hex")));
	}
	if (rec.observedTimeUnixNano !== undefined) {
		parts.push(encodeFixed64(11, rec.observedTimeUnixNano));
	}
	return Buffer.concat(parts);
}

function decodeLogRecord(buf) {
	const rec = {
		timeUnixNano: 0n,
		observedTimeUnixNano: 0n,
		severityNumber: 0,
		severityText: "",
		body: undefined,
		attributes: {},
		traceId: "",
		spanId: "",
	};
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_FIXED64) {
			rec.timeUnixNano = data;
		} else if (field === 2 && wireType === WIRE_VARINT) {
			rec.severityNumber = Number(data);
		} else if (field === 3 && wireType === WIRE_LEN) {
			rec.severityText = data.toString("utf8");
		} else if (field === 5 && wireType === WIRE_LEN) {
			rec.body = decodeAnyValue(data);
		} else if (field === 6 && wireType === WIRE_LEN) {
			const kv = decodeKeyValue(data);
			rec.attributes[kv.key] = kv.value;
		} else if (field === 9 && wireType === WIRE_LEN) {
			rec.traceId = data.toString("hex");
		} else if (field === 10 && wireType === WIRE_LEN) {
			rec.spanId = data.toString("hex");
		} else if (field === 11 && wireType === WIRE_FIXED64) {
			rec.observedTimeUnixNano = data;
		}
	});
	return rec;
}

function encodeScopeLogs(scopeLogs) {
	const parts = [];
	if (scopeLogs.scope) {
		parts.push(encodeLengthDelimited(1, encodeInstrumentationScope(scopeLogs.scope)));
	}
	for (const rec of scopeLogs.logRecords ?? []) {
		parts.push(encodeLengthDelimited(2, encodeLogRecord(rec)));
	}
	return Buffer.concat(parts);
}

function decodeScopeLogs(buf) {
	const out = { scope: null, logRecords: [] };
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			out.scope = decodeInstrumentationScope(data);
		} else if (field === 2 && wireType === WIRE_LEN) {
			out.logRecords.push(decodeLogRecord(data));
		}
	});
	return out;
}

function encodeResourceLogs(rl) {
	const parts = [];
	if (rl.resource) {
		parts.push(encodeLengthDelimited(1, encodeResource(rl.resource)));
	}
	for (const sl of rl.scopeLogs ?? []) {
		parts.push(encodeLengthDelimited(2, encodeScopeLogs(sl)));
	}
	return Buffer.concat(parts);
}

function decodeResourceLogs(buf) {
	const out = { resource: null, scopeLogs: [] };
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			out.resource = decodeResource(data);
		} else if (field === 2 && wireType === WIRE_LEN) {
			out.scopeLogs.push(decodeScopeLogs(data));
		}
	});
	return out;
}

export function encodeExportLogsServiceRequest(req) {
	const parts = [];
	for (const rl of req.resourceLogs ?? []) {
		parts.push(encodeLengthDelimited(1, encodeResourceLogs(rl)));
	}
	return Buffer.concat(parts);
}

export function decodeExportLogsServiceRequest(buf) {
	const out = { resourceLogs: [] };
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			out.resourceLogs.push(decodeResourceLogs(data));
		}
	});
	return out;
}

export function encodeExportLogsServiceResponse(resp = {}) {
	if (!resp.partialSuccess) {
		return Buffer.alloc(0);
	}
	const psParts = [];
	if (resp.partialSuccess.rejectedLogRecords) {
		psParts.push(encodeVarintField(1, BigInt(resp.partialSuccess.rejectedLogRecords)));
	}
	if (resp.partialSuccess.errorMessage) {
		psParts.push(encodeLengthDelimited(2, resp.partialSuccess.errorMessage));
	}
	return encodeLengthDelimited(1, Buffer.concat(psParts));
}

export function decodeExportLogsServiceResponse(buf) {
	const out = { partialSuccess: null };
	iterateFields(buf, (field, wireType, data) => {
		if (field === 1 && wireType === WIRE_LEN) {
			const ps = { rejectedLogRecords: 0n, errorMessage: "" };
			iterateFields(data, (psField, psWireType, psData) => {
				if (psField === 1 && psWireType === WIRE_VARINT) {
					ps.rejectedLogRecords = BigInt.asIntN(64, psData);
				} else if (psField === 2 && psWireType === WIRE_LEN) {
					ps.errorMessage = psData.toString("utf8");
				}
			});
			out.partialSuccess = ps;
		}
	});
	return out;
}

export function encodeGrpcFrame(payload, compressedFlag = 0) {
	if (compressedFlag !== 0 && compressedFlag !== 1) {
		throw new Error(`Invalid gRPC compressed flag: ${compressedFlag}`);
	}
	const bytes = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
	const header = Buffer.alloc(5);
	header[0] = compressedFlag;
	header.writeUInt32BE(bytes.length, 1);
	return Buffer.concat([header, bytes]);
}

export function decodeGrpcFrame(frame) {
	const bytes = Buffer.isBuffer(frame) ? frame : Buffer.from(frame);
	if (bytes.length < 5) {
		throw new Error(`Truncated gRPC frame header: got ${bytes.length} bytes`);
	}
	const compressedFlag = bytes[0];
	const declaredLength = bytes.readUInt32BE(1);
	const payload = bytes.subarray(5);
	if (payload.length !== declaredLength) {
		throw new Error(
			`gRPC frame length mismatch: header declares ${declaredLength} bytes, got ${payload.length}`,
		);
	}
	return { compressedFlag, declaredLength, payload };
}
