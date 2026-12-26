fn main() {
    if presidio_kernel::ner_worker::serve().is_err() {
        std::process::exit(1);
    }
}
