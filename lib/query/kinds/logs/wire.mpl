from Logs import LogRow

pub fn log_row_json(row :: LogRow) -> String do
  # The JSON literal syntax cannot use the Mesh keyword service as a key.
  """
  {"ts_ns":"#{row.cursor.ts_ns}","rec_seq":"#{U64.to_string(row.cursor.rec_seq)}",
   "env":#{Json.encode_string(row.env)},"service":#{Json.encode_string(row.service_name)},
   "release":#{Json.encode_string(row.release)},"severity":#{row.severity},
   "template_id":"#{U64.to_string(row.template_id)}","event_id":"#{U64.to_string(row.event_id)}",
   "body":#{Json.encode_string(row.body)}}
  """
end
