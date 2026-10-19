#[test]
fn formats_numbers() {
    let mut buf = itoa::Buffer::new();
    assert_eq!(buf.format(1234u32), "1234");
}

paste::paste! {
    #[test]
    fn [<pasted_ answer>]() {
        assert_eq!(6 * 7, 42);
    }
}
