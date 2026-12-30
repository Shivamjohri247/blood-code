.PHONY: build test lint run
build:
	blood build blood_code.main -o target/blood-code
test:
	blood test
lint:
	blood check && blood lint
run: build
	./target/blood-code
