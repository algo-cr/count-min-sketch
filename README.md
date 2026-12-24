# count-min-sketch

Pure-Crystal, mergeable Count-Min Sketch (Cormode & Muthukrishnan, 2005) for sub-linear streaming frequency estimation with compact `"CMS1"` binary serialization.

## Features

- Never underestimates: for any item `x`, `estimate(x) >= true_count(x)`.
- Configurable error bounds via `CountMinSketch.from_error(epsilon, delta)` (`estimate(x) <= true_count(x) + epsilon * total` with probability at least `1 - delta`).
- Value overloads for `Bytes`, `String`, `Int64`, `UInt64`, `Float64`, and `Bool`, plus pre-hashed `#add_hash` / `#estimate_hash` APIs powered by `xxhash`.
- Associative, commutative distributed merging (`#merge`) across shards.
- Compact little-endian `"CMS1"` binary serialization (`#serialize` / `.deserialize`) with strict payload validation (`CountMinSketch::Error`).

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  count-min-sketch:
    github: algo-cr/count-min-sketch
    version: ~> 1.0.0
```

Requires Crystal `>= 1.22.0`.

## Usage

```crystal
require "count-min-sketch"

cms = CountMinSketch.from_error(0.001, 0.01)
cms.add("page:/home", 10_u64)
cms.add("page:/about")
cms.add(42_u64, 5_u64)

cms.estimate("page:/home") # => >= 10_u64
cms.total                  # => 16_u64

# Serialize & merge across shards ("CMS1" wire format)
bytes = cms.serialize
other = CountMinSketch.deserialize(bytes)
cms.merge(other)
```

## Wire Format (`CMS1`)

All fields are little-endian:

```text
[MAGIC:u32 = 0x434D5331 ("CMS1")]
[width:u32]
[depth:u32]
[total:u64]
[counter:u64] * (width * depth)
```

## Development

```bash
shards install
crystal tool format --check src spec bench
crystal spec
crystal spec -Dexecution_context
crystal build --release --no-debug -Dexecution_context bench/benchmark.cr -o /tmp/count-min-sketch-bench
/tmp/count-min-sketch-bench
/tmp/count-min-sketch-bench --json
```

## License

MIT — see [LICENSE](LICENSE).
