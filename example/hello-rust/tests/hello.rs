#[test]
fn formats_numbers() {
    let mut buf = itoa::Buffer::new();
    assert_eq!(buf.format(2026u32), "2026");
}
