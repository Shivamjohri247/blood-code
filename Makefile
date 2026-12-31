.PHONY: build test lint run check-comments
build:
	blood build blood_code.main -o target/blood-code
test:
	blood test
lint:
	blood check && blood lint
	make check-comments
check-comments:
	@echo "Checking for comments in .blood files..."
	@! grep -rnE '^\s*(//|#)' --include="*.blood" . 2>/dev/null | grep -v "^\s*//" | grep -v "^\s*#" || (echo "ERROR: Comments found in .blood files (garden rule 5)" && exit 1)
run: build
	./target/blood-code
