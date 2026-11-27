@native("bind_index_launch_parser")
pub fn launch_parser(executable :: String, language :: String, source :: Bytes) -> Bytes!String

@native("bind_index_parser_limits")
pub fn parser_limits() -> Int

@native("bind_index_read_source")
pub fn read_source() -> Bytes!String
