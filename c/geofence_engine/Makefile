CC      := gcc
CFLAGS  := -Wall -Wextra -Wpedantic -Werror -O2 -std=c11 -fPIC
LDFLAGS := -shared -lm

SRCS    := src/geofence.c src/polygon_utils.c
OBJS    := $(SRCS:.c=.o)
TARGET  := libgeofence.so

# Test binary
TEST_SRCS := test/test_geofence.c
TEST_BIN  := test/test_geofence

# Bench binary
BENCH_SRCS := test/bench.c
BENCH_BIN  := test/bench

# Maximum acceptable worst-case time for 10k-vertex polygon check (milliseconds)
BENCH_MAX_MS := 1

.PHONY: all test bench bench-assert clean

all: $(TARGET)

$(TARGET): $(OBJS)
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

test: $(TARGET) $(TEST_BIN)
	./$(TEST_BIN)

$(TEST_BIN): $(TEST_SRCS) $(TARGET)
	$(CC) $(CFLAGS) -o $@ $(TEST_SRCS) -L. -lgeofence -Wl,-rpath,.

bench: $(TARGET) $(BENCH_BIN)
	./$(BENCH_BIN)

$(BENCH_BIN): $(BENCH_SRCS) $(TARGET)
	$(CC) $(CFLAGS) -o $@ $(BENCH_SRCS) -L. -lgeofence -Wl,-rpath,.

bench-assert: bench
	@echo "Verifying 10k-vertex worst case < $(BENCH_MAX_MS)ms..."
	@./$(BENCH_BIN) --assert-max-ms=$(BENCH_MAX_MS)
	@echo "Bench: PASS"

clean:
	rm -f $(OBJS) $(TARGET) $(TEST_BIN) $(BENCH_BIN)
