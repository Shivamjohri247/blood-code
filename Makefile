.PHONY: build test lint run check-comments check-hygiene check-commits
build:
	blood build blood_code.main -o target/blood-code
test:
	blood test
lint:
	blood check && blood lint
	make check-comments
check-comments:
	python3 -I .github/scripts/check-comments.py
check-hygiene:
	.github/scripts/check-hygiene.sh
check-commits:
	@git log --format='%B' -50 | grep -qiE '^Co-Authored-By:|^Co-authored-by:|^generated with.*claude' && (echo "ERROR: AI attribution found in recent commits" && exit 1) || true
run: build
	./target/blood-code
