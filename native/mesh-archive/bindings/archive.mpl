@native("bind_mesh_archive_open")
pub fn open(parent :: Bytes) -> Int

@native("bind_mesh_archive_push")
pub fn push(handle :: Int, chunk :: Bytes) -> Bool

@native("bind_mesh_archive_close")
pub fn close(handle :: Int, completed :: Bool) -> String!String
