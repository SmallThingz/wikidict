# Linux: Blood bootstrap seed 3ceccbd2, LLVM 18, libjansson-dev, libssl-dev, nlohmann-json3-dev.
# Set BLOOD and BLOOD_RUST_RUNTIME to bootstrap/seed and bootstrap/libblood_runtime_blood.a.
# make test && tools/import.sh English.jsonl.gz English en English
BLOOD ?= blood
CFLAGS ?= -O2 -Wall -Wextra -Werror
.PHONY: all test
all: build/kaikki build/libdictffi.so

build/kaikki: tools/kaikki.blood tools/io.c
	mkdir -p build
	$(BLOOD) build --emit obj -O2 tools/kaikki.blood -o build/kaikki.ll
	$(CC) $(CPPFLAGS) $(CFLAGS) tools/io.c build/kaikki.o "$(BLOOD_RUST_RUNTIME)" -Wl,-z,muldefs $(LDFLAGS) -ljansson -lm -ldl -lpthread -o $@

build/libarticle.a: renderer/article.rs renderer/learning.rs renderer/sections.rs
	mkdir -p build
	rustc --edition 2021 --crate-type staticlib -O -C panic=abort $< -o $@

build/libdictffi.so: renderer/src/ffi/reader.cpp renderer/src/ffi/dict.h renderer/src/ffi/index.hpp build/libarticle.a
	mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -std=c++20 -O2 -Wall -Wextra -fPIC -shared $< build/libarticle.a -Wl,--exclude-libs,ALL -ldl -lpthread -lz -o $@

build/sections: tools/sections.cpp renderer/src/ffi/index.hpp
	mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -std=c++20 -O3 -Wall -Wextra $< -lz -lcrypto -o $@

build/test-sections.so: renderer/sections.rs
	mkdir -p build
	rustc --edition 2021 -O --crate-type cdylib $< -l z -o $@

build/test-index-read: tools/test_index_read.cpp renderer/src/ffi/index.hpp
	mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -std=c++20 -O2 -Wall -Wextra $< -lz -o $@

test: all build/sections build/test-sections.so build/test-index-read
	build/test-index-read
	rustc --edition 2021 -O --test renderer/learning.rs -o build/test-learning
	build/test-learning
	python3 tools/test_search_api.py
	python3 tools/test_import.py
	python3 tools/test_selective.py
