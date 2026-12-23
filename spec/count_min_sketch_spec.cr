require "./spec_helper"

describe CountMinSketch do
  it "exposes VERSION and validates constructor parameters" do
    CountMinSketch::VERSION.should eq("0.1.0")

    expect_raises(ArgumentError) { CountMinSketch.new(0, 4) }
    expect_raises(ArgumentError) { CountMinSketch.new(-1, 4) }
    expect_raises(ArgumentError) { CountMinSketch.new(10, 0) }
    expect_raises(ArgumentError) { CountMinSketch.new(10, -2) }
    expect_raises(ArgumentError) { CountMinSketch.new(100_000, 100_000) }
    expect_raises(ArgumentError) { CountMinSketch.new(4, 2, Slice(UInt64).new(5, 0_u64)) }

    expect_raises(ArgumentError) { CountMinSketch.from_error(0.0, 0.01) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(-0.01, 0.01) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(1.0, 0.01) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(1.5, 0.01) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(Float64::NAN, 0.01) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(0.01, 0.0) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(0.01, -0.5) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(0.01, 1.0) }
    expect_raises(ArgumentError) { CountMinSketch.from_error(0.01, Float64::NAN) }

    cms = CountMinSketch.from_error(0.001, 0.01)
    cms.width.should eq((Math::E / 0.001).ceil.to_i32)
    cms.depth.should eq(Math.log(1.0 / 0.01).ceil.to_i32)
  end

  it "starts empty and supports all value overloads and lifecycle utilities" do
    cms = CountMinSketch.from_error(epsilon: 0.01, delta: 0.01)
    cms.empty?.should be_true
    cms.total.should eq(0_u64)

    cms.add("alpha", 5_u64)
    cms.add("beta")
    cms.add(Bytes[1_u8, 2_u8, 3_u8], 3_u64)
    cms.add(Bytes.empty, 2_u64)
    cms.add(-10_i64, 2_u64)
    cms.add(99_u64, 7_u64)
    cms.add(2.5_f64, 4_u64)
    cms.add(true, 1_u64)
    cms.add(false, 6_u64)
    cms.add("zero", 0_u64)

    cms.empty?.should be_false
    cms.total.should eq(31_u64)
    cms.estimate("alpha").should eq(5_u64)
    cms.estimate("beta").should eq(1_u64)
    cms.estimate(Bytes[1_u8, 2_u8, 3_u8]).should eq(3_u64)
    cms.estimate(Bytes.empty).should eq(2_u64)
    cms.estimate(-10_i64).should eq(2_u64)
    cms.estimate(99_u64).should eq(7_u64)
    cms.estimate(2.5_f64).should eq(4_u64)
    cms.estimate(true).should eq(1_u64)
    cms.estimate(false).should eq(6_u64)
    cms.estimate("unseen").should eq(0_u64)

    copy = cms.dup
    copy.should eq(cms)
    copy.add("alpha", 1_u64)
    copy.should_not eq(cms)
    cms.estimate("alpha").should eq(5_u64)
    copy.estimate("alpha").should eq(6_u64)

    copy.clear
    copy.empty?.should be_true
    copy.total.should eq(0_u64)
    copy.estimate("alpha").should eq(0_u64)
  end

  it "supports add_hash/estimate_hash and matches XXHash64 little-endian byte encoding" do
    cms_typed = CountMinSketch.new(1024, 5)
    cms_bytes = CountMinSketch.new(1024, 5)

    u_val = 0x0123_4567_89AB_CDEF_u64
    i_val = -987_654_321_012_i64
    f_val = -3.141592653589793_f64

    cms_typed.add(u_val, 3_u64)
    cms_typed.add(i_val, 4_u64)
    cms_typed.add(f_val, 5_u64)

    u_buf = IO::Memory.new(8)
    u_buf.write_bytes(u_val, IO::ByteFormat::LittleEndian)
    i_buf = IO::Memory.new(8)
    i_buf.write_bytes(i_val, IO::ByteFormat::LittleEndian)
    f_buf = IO::Memory.new(8)
    f_buf.write_bytes(f_val, IO::ByteFormat::LittleEndian)

    cms_bytes.add(u_buf.to_slice, 3_u64)
    cms_bytes.add(i_buf.to_slice, 4_u64)
    cms_bytes.add(f_buf.to_slice, 5_u64)

    cms_typed.should eq(cms_bytes)
    cms_typed.estimate(u_val).should eq(cms_bytes.estimate(u_buf.to_slice))
    cms_typed.estimate(i_val).should eq(cms_bytes.estimate(i_buf.to_slice))
    cms_typed.estimate(f_val).should eq(cms_bytes.estimate(f_buf.to_slice))

    # Direct pre-hashed API
    cms_hash = CountMinSketch.new(256, 4)
    payload = "prehashed-key".to_slice
    h1 = XXHash.hash64(payload, 0_u64)
    h2 = XXHash.hash64(payload, CountMinSketch::SEED_2)
    cms_hash.add_hash(h1, h2, 11_u64)
    cms_hash.add_hash(h1, h2, 0_u64)
    cms_hash.total.should eq(11_u64)
    cms_hash.estimate_hash(h1, h2).should eq(11_u64)
    cms_hash.estimate("prehashed-key").should eq(11_u64)
  end

  it "never underestimates even under extreme hash collisions" do
    # Tiny width forces heavy collisions on every cell
    cms = CountMinSketch.new(8, 3)
    exact = Hash(Int64, UInt64).new(0_u64)

    2_000.times do |i|
      key = (i % 250).to_i64
      w = ((i % 13) + 1).to_u64
      cms.add(key, w)
      exact[key] += w
    end

    exact.each do |key, true_count|
      cms.estimate(key).should be >= true_count
    end
  end

  it "satisfies additive error bounds on a Zipfian stream" do
    epsilon = 0.002
    delta = 0.001
    cms = CountMinSketch.from_error(epsilon: epsilon, delta: delta)
    exact = Hash(UInt64, UInt64).new(0_u64)

    # Zipf(s = 1.1) over 5,000 ranks using inverse-CDF sampling
    num_ranks = 5_000
    cdf = Array(Float64).new(num_ranks)
    acc = 0.0
    num_ranks.times do |i|
      acc += 1.0 / ((i + 1).to_f64 ** 1.1)
      cdf << acc
    end

    rng = Random.new(12345)
    100_000.times do
      target = rng.rand * acc
      idx = cdf.bsearch_index { |v| v >= target } || (num_ranks - 1)
      key = idx.to_u64
      cms.add(key)
      exact[key] += 1_u64
    end

    cms.total.should eq(100_000_u64)
    max_err = (epsilon * cms.total.to_f64).ceil.to_u64
    exceeded = 0

    exact.each do |key, true_count|
      est = cms.estimate(key)
      est.should be >= true_count
      exceeded += 1 if est > true_count + max_err
    end

    (exceeded.to_f64 / exact.size.to_f64).should be <= delta * 5.0
  end

  it "satisfies additive error bounds on a skewed heavy-hitter stream" do
    epsilon = 0.002
    delta = 0.001
    cms = CountMinSketch.from_error(epsilon: epsilon, delta: delta)
    exact = Hash(String, UInt64).new(0_u64)

    # Heavy hitters
    10.times do |i|
      key = "hot-#{i}"
      cnt = ((10 - i) * 1_000).to_u64
      cms.add(key, cnt)
      exact[key] += cnt
    end

    # Long tail
    10_000.times do |i|
      key = "tail-#{i}"
      cnt = ((i % 5) + 1).to_u64
      cms.add(key, cnt)
      exact[key] += cnt
    end

    max_err = (epsilon * cms.total.to_f64).ceil.to_u64
    exceeded = 0

    exact.each do |key, true_count|
      est = cms.estimate(key)
      # Never underestimates
      est.should be >= true_count
      exceeded += 1 if est > true_count + max_err
    end

    # Failure rate must stay well within delta
    (exceeded.to_f64 / exact.size.to_f64).should be <= delta * 5.0
  end

  it "satisfies merge associativity, commutativity, identity, and partition equivalence" do
    a = CountMinSketch.new(512, 4)
    b = CountMinSketch.new(512, 4)
    c = CountMinSketch.new(512, 4)
    empty = CountMinSketch.new(512, 4)
    whole = CountMinSketch.new(512, 4)

    1_500.times do |i|
      k = "k-#{i % 200}"
      w = (i % 7 + 1).to_u64
      whole.add(k, w)
      case i % 3
      when 0 then a.add(k, w)
      when 1 then b.add(k, w)
      else        c.add(k, w)
      end
    end

    a.dup.merge(empty).should eq(a)
    empty.dup.merge(a).should eq(a)
    a.dup.merge(b).should eq(b.dup.merge(a))

    left = a.dup.merge(b).merge(c)
    right = a.dup.merge(b.dup.merge(c))
    left.should eq(right)
    left.should eq(whole)

    expect_raises(ArgumentError) do
      a.dup.merge(CountMinSketch.new(256, 4))
    end
    expect_raises(ArgumentError) do
      a.dup.merge(CountMinSketch.new(512, 5))
    end
  end

  it "round-trips through CMS1 binary serialization and rejects malformed payloads" do
    cms = CountMinSketch.new(256, 5)
    1_000.times { |i| cms.add("evt-#{i % 50}", 3_u64) }

    bytes = cms.serialize
    bytes.size.should eq(CountMinSketch::HEADER_SIZE + 256 * 5 * 8)

    # Verify wire header layout ("CMS1" LE, width, depth, total)
    io = IO::Memory.new(bytes, writable: false)
    io.read_bytes(UInt32, IO::ByteFormat::LittleEndian).should eq(CountMinSketch::MAGIC)
    io.read_bytes(UInt32, IO::ByteFormat::LittleEndian).should eq(256_u32)
    io.read_bytes(UInt32, IO::ByteFormat::LittleEndian).should eq(5_u32)
    io.read_bytes(UInt64, IO::ByteFormat::LittleEndian).should eq(3_000_u64)

    rt = CountMinSketch.deserialize(bytes)
    rt.should eq(cms)
    rt.estimate("evt-7").should eq(cms.estimate("evt-7"))

    # Empty sketch round-trip
    empty = CountMinSketch.new(16, 2)
    CountMinSketch.deserialize(empty.serialize).should eq(empty)

    # Truncated header
    expect_raises(CountMinSketch::Error, /Truncated/) { CountMinSketch.deserialize(Bytes.empty) }
    expect_raises(CountMinSketch::Error, /Truncated/) { CountMinSketch.deserialize(Bytes.new(8)) }

    # Bad magic
    expect_raises(CountMinSketch::Error, /magic/) { CountMinSketch.deserialize(Bytes.new(28, 0_u8)) }

    # Truncated body and trailing bytes
    expect_raises(CountMinSketch::Error, /payload size/) { CountMinSketch.deserialize(bytes[0, bytes.size - 8]) }
    extra = Bytes.new(bytes.size + 1, 0_u8)
    extra.copy_from(bytes)
    expect_raises(CountMinSketch::Error, /payload size/) { CountMinSketch.deserialize(extra) }

    # Zero width or depth
    zero_w = IO::Memory.new(20)
    zero_w.write_bytes(CountMinSketch::MAGIC, IO::ByteFormat::LittleEndian)
    zero_w.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
    zero_w.write_bytes(4_u32, IO::ByteFormat::LittleEndian)
    zero_w.write_bytes(0_u64, IO::ByteFormat::LittleEndian)
    expect_raises(CountMinSketch::Error, /dimensions/) { CountMinSketch.deserialize(zero_w.to_slice) }

    zero_d = IO::Memory.new(20)
    zero_d.write_bytes(CountMinSketch::MAGIC, IO::ByteFormat::LittleEndian)
    zero_d.write_bytes(4_u32, IO::ByteFormat::LittleEndian)
    zero_d.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
    zero_d.write_bytes(0_u64, IO::ByteFormat::LittleEndian)
    expect_raises(CountMinSketch::Error, /dimensions/) { CountMinSketch.deserialize(zero_d.to_slice) }

    # Overflowing dimensions
    huge = IO::Memory.new(20)
    huge.write_bytes(CountMinSketch::MAGIC, IO::ByteFormat::LittleEndian)
    huge.write_bytes(100_000_u32, IO::ByteFormat::LittleEndian)
    huge.write_bytes(100_000_u32, IO::ByteFormat::LittleEndian)
    huge.write_bytes(0_u64, IO::ByteFormat::LittleEndian)
    expect_raises(CountMinSketch::Error, /exceed maximum size/) { CountMinSketch.deserialize(huge.to_slice) }
  end
end
