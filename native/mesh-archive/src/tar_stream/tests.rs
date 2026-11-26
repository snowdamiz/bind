use super::*;

#[test]
fn checkout_limits_apply_before_creating_an_excess_file() {
    let mut tar = TarStream::new(tempfile::tempdir().unwrap());
    tar.files = MAX_FILES - 1;
    tar.written = MAX_WRITTEN - MAX_FILE_BYTES;
    let file = tar
        .create_file(Path::new("last.ts"), MAX_FILE_BYTES)
        .unwrap();
    assert_eq!(tar.files, MAX_FILES);
    assert_eq!(tar.written, MAX_WRITTEN);
    assert_eq!(
        tar.create_file(Path::new("count.ts"), 0).unwrap_err(),
        "ARCHIVE_CHECKOUT_LIMIT"
    );
    tar.files -= 1;
    assert_eq!(
        tar.create_file(Path::new("total.ts"), 1).unwrap_err(),
        "ARCHIVE_CHECKOUT_LIMIT"
    );
    assert_eq!(tar.root.path().read_dir().unwrap().count(), 1);
    drop(file);
}
