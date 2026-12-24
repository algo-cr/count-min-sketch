require "math"
require "xxhash"

# Mergeable Count-Min Sketch (Cormode & Muthukrishnan, 2005) for sub-linear
# streaming frequency estimation.
#
# Guarantees that for any item `x`, `estimate(x) >= true_count(x)` and, with
# probability at least `1 - delta`, `estimate(x) <= true_count(x) + epsilon * total`.
#
# ```
# require "count-min-sketch"
#
# cms = CountMinSketch.from_error(0.001, 0.01)
# cms.add("page:/home", 10_u64)
# cms.add("page:/about")
# cms.estimate("page:/home") # => >= 10_u64
# cms.total                  # => 11_u64
# ```
class CountMinSketch
  # Current shard version.
  VERSION = "1.0.0"

  # Little-endian 4-byte wire-format magic (`"CMS1"`).
  MAGIC = 0x434D_5331_u32

  # Serialized `"CMS1"` header size in bytes (`magic + width + depth + total`).
  HEADER_SIZE = 20

  # Secondary XXH64 seed used for Kirsch-Mitzenmacher double hashing.
  SEED_2 = 0x9E3779B185EBCA87_u64

  # Raised when deserializing an invalid or corrupted `"CMS1"` payload.
  class Error < Exception
  end

  # Number of counter columns per row.
  getter width : Int32

  # Number of independent hash rows.
  getter depth : Int32

  # Cumulative sum of all counts added to this sketch.
  getter total : UInt64 = 0_u64

  # Flat row-major counter table of length `width * depth`.
  getter table : Slice(UInt64)

  @width_mask : UInt64
  @is_pow2 : Bool

  # Creates a new `CountMinSketch` with *width* columns and *depth* rows.
  #
  # Optionally accepts an existing row-major *table* slice of length
  # `width * depth` and an initial *total* count. Raises `ArgumentError` if
  # dimensions are non-positive, overflow `Int32`, or mismatch *table*.
  def initialize(@width : Int32, @depth : Int32, table : Slice(UInt64)? = nil, @total : UInt64 = 0_u64)
    raise ArgumentError.new("CountMinSketch width must be > 0") if @width <= 0
    raise ArgumentError.new("CountMinSketch depth must be > 0") if @depth <= 0
    cell_count = @width.to_i64 * @depth.to_i64
    raise ArgumentError.new("CountMinSketch table dimensions overflow Int32") if cell_count > Int32::MAX

    @is_pow2 = (@width & (@width - 1)) == 0
    @width_mask = (@width - 1).to_u64!

    if tbl = table
      raise ArgumentError.new("CountMinSketch table size mismatch: expected #{cell_count}, got #{tbl.size}") unless tbl.size.to_i64 == cell_count
      @table = tbl
    else
      @table = Slice(UInt64).new(cell_count.to_i32, 0_u64)
    end
  end

  # Constructs a `CountMinSketch` sized for additive error factor *epsilon*
  # (`width = ceil(e / epsilon)`) and failure probability *delta*
  # (`depth = ceil(ln(1 / delta))`).
  def self.from_error(epsilon : Float64 = 0.001, delta : Float64 = 0.01) : CountMinSketch
    if epsilon <= 0.0 || epsilon >= 1.0 || epsilon.nan?
      raise ArgumentError.new("CountMinSketch epsilon must be in (0, 1)")
    end
    if delta <= 0.0 || delta >= 1.0 || delta.nan?
      raise ArgumentError.new("CountMinSketch delta must be in (0, 1)")
    end

    width_f = (Math::E / epsilon).ceil
    if width_f > Int32::MAX
      raise ArgumentError.new("CountMinSketch width overflows Int32 for epsilon=#{epsilon}")
    end

    width = width_f.to_i32
    depth = Math.max(1, Math.log(1.0 / delta).ceil.to_i32)
    new(width, depth)
  end

  # Increments the sketch counters for precomputed 64-bit hash pair
  # `(h1, h2)` by *count* (a no-op when `count == 0`).
  @[AlwaysInline]
  def add_hash(h1 : UInt64, h2 : UInt64, count : UInt64 = 1_u64) : Nil
    return if count == 0_u64
    step = h2 | 1_u64
    ptr = @table.to_unsafe
    w = @width
    d = @depth

    if @is_pow2
      mask = @width_mask
      if d == 4
        h = h1
        ptr[(h & mask).to_i32!] &+= count
        h &+= step
        ptr[w + (h & mask).to_i32!] &+= count
        h &+= step
        ptr[(w << 1) + (h & mask).to_i32!] &+= count
        h &+= step
        ptr[(w * 3) + (h & mask).to_i32!] &+= count
      else
        h = h1
        row_off = 0
        r = 0
        while r < d
          ptr[row_off + (h & mask).to_i32!] &+= count
          h &+= step
          row_off += w
          r += 1
        end
      end
    else
      w_u64 = w.to_u64!
      h = h1
      row_off = 0
      r = 0
      while r < d
        col = (h % w_u64).to_i32!
        ptr[row_off + col] &+= count
        h &+= step
        row_off += w
        r += 1
      end
    end

    @total &+= count
  end

  # Hashes *bytes* with XXH64 and increments its frequency by *count*.
  @[AlwaysInline]
  def add(bytes : Bytes, count : UInt64 = 1_u64) : Nil
    h1, h2 = CountMinSketch.hash_pair(bytes)
    add_hash(h1, h2, count)
  end

  # Hashes *value*'s UTF-8 bytes with XXH64 and increments its frequency by *count*.
  @[AlwaysInline]
  def add(value : String, count : UInt64 = 1_u64) : Nil
    add(value.to_slice, count)
  end

  # Hashes a 64-bit signed integer with XXH64 and increments its frequency by *count*.
  @[AlwaysInline]
  def add(value : Int64, count : UInt64 = 1_u64) : Nil
    h1, h2 = CountMinSketch.hash_u64_pair(value.to_u64!)
    add_hash(h1, h2, count)
  end

  # Hashes a 64-bit unsigned integer with XXH64 and increments its frequency by *count*.
  @[AlwaysInline]
  def add(value : UInt64, count : UInt64 = 1_u64) : Nil
    h1, h2 = CountMinSketch.hash_u64_pair(value)
    add_hash(h1, h2, count)
  end

  # Hashes a 64-bit IEEE-754 float (bit pattern) with XXH64 and increments its frequency by *count*.
  @[AlwaysInline]
  def add(value : Float64, count : UInt64 = 1_u64) : Nil
    h1, h2 = CountMinSketch.hash_u64_pair(value.unsafe_as(UInt64))
    add_hash(h1, h2, count)
  end

  # Hashes a boolean (`1_u8` or `0_u8`) with XXH64 and increments its frequency by *count*.
  def add(value : Bool, count : UInt64 = 1_u64) : Nil
    v = value ? 1_u8 : 0_u8
    add(Bytes.new(pointerof(v), 1), count)
  end

  # Returns the minimum counter estimate across all rows for precomputed
  # 64-bit hash pair `(h1, h2)`.
  @[AlwaysInline]
  def estimate_hash(h1 : UInt64, h2 : UInt64) : UInt64
    step = h2 | 1_u64
    ptr = @table.to_unsafe
    w = @width
    d = @depth

    if @is_pow2
      mask = @width_mask
      if d == 4
        v0 = ptr[(h1 & mask).to_i32!]
        h = h1 &+ step
        v1 = ptr[w + (h & mask).to_i32!]
        h &+= step
        v2 = ptr[(w << 1) + (h & mask).to_i32!]
        h &+= step
        v3 = ptr[(w * 3) + (h & mask).to_i32!]
        m0 = v0 < v1 ? v0 : v1
        m1 = v2 < v3 ? v2 : v3
        return m0 < m1 ? m0 : m1
      end

      min_val = UInt64::MAX
      h = h1
      row_off = 0
      r = 0
      while r < d
        v = ptr[row_off + (h & mask).to_i32!]
        min_val = v if v < min_val
        h &+= step
        row_off += w
        r += 1
      end
      min_val
    else
      w_u64 = w.to_u64!
      min_val = UInt64::MAX
      h = h1
      row_off = 0
      r = 0
      while r < d
        col = (h % w_u64).to_i32!
        v = ptr[row_off + col]
        min_val = v if v < min_val
        h &+= step
        row_off += w
        r += 1
      end
      min_val
    end
  end

  # Returns the estimated frequency for *bytes*.
  @[AlwaysInline]
  def estimate(bytes : Bytes) : UInt64
    h1, h2 = CountMinSketch.hash_pair(bytes)
    estimate_hash(h1, h2)
  end

  # Returns the estimated frequency for *value*'s UTF-8 bytes.
  @[AlwaysInline]
  def estimate(value : String) : UInt64
    estimate(value.to_slice)
  end

  # Returns the estimated frequency for a 64-bit signed integer.
  @[AlwaysInline]
  def estimate(value : Int64) : UInt64
    h1, h2 = CountMinSketch.hash_u64_pair(value.to_u64!)
    estimate_hash(h1, h2)
  end

  # Returns the estimated frequency for a 64-bit unsigned integer.
  @[AlwaysInline]
  def estimate(value : UInt64) : UInt64
    h1, h2 = CountMinSketch.hash_u64_pair(value)
    estimate_hash(h1, h2)
  end

  # Returns the estimated frequency for a 64-bit IEEE-754 float.
  @[AlwaysInline]
  def estimate(value : Float64) : UInt64
    h1, h2 = CountMinSketch.hash_u64_pair(value.unsafe_as(UInt64))
    estimate_hash(h1, h2)
  end

  # Returns the estimated frequency for a boolean.
  def estimate(value : Bool) : UInt64
    v = value ? 1_u8 : 0_u8
    estimate(Bytes.new(pointerof(v), 1))
  end

  # Merges *other* into `self` in-place via element-wise counter addition and
  # returns `self`. Raises `ArgumentError` if dimensions differ.
  def merge(other : CountMinSketch) : self
    unless @width == other.width && @depth == other.depth
      raise ArgumentError.new("Cannot merge CountMinSketch of (#{other.width}x#{other.depth}) into (#{@width}x#{@depth})")
    end
    n = @table.size
    dst = @table.to_unsafe
    src = other.table.to_unsafe
    i = 0
    while i < n
      dst[i] &+= src[i]
      i += 1
    end
    @total &+= other.total
    self
  end

  # Resets all counters and `total` to zero.
  def clear : Nil
    Intrinsics.memset(@table.to_unsafe.as(Void*), 0_u8, (@table.size.to_u64! * 8_u64), false)
    @total = 0_u64
  end

  # Returns `true` if no counts have been recorded (`total == 0`).
  def empty? : Bool
    @total == 0_u64
  end

  # Returns a deep copy of this sketch.
  def dup : CountMinSketch
    n = @table.size
    buf = Pointer(UInt64).malloc(n)
    Intrinsics.memcpy(buf.as(Void*), @table.to_unsafe.as(Void*), (n.to_u64! * 8_u64), false)
    CountMinSketch.new(@width, @depth, Slice(UInt64).new(buf, n), @total)
  end

  # Returns `true` if *other* has identical dimensions, `total`, and counter table.
  def ==(other : CountMinSketch) : Bool
    @width == other.width && @depth == other.depth && @total == other.total && @table == other.table
  end

  # Binary encoding (`"CMS1"`):
  # `[MAGIC:u32][width:u32][depth:u32][total:u64]([counter:u64] * width * depth)`
  def serialize : Bytes
    table_bytes = @table.size.to_u64! * 8_u64
    total_bytes = HEADER_SIZE + table_bytes.to_i32!
    {% if flag?(:big_endian) %}
      io = IO::Memory.new(total_bytes)
      io.write_bytes(MAGIC, IO::ByteFormat::LittleEndian)
      io.write_bytes(@width.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(@depth.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(@total, IO::ByteFormat::LittleEndian)
      @table.each do |v|
        io.write_bytes(v, IO::ByteFormat::LittleEndian)
      end
      io.to_slice
    {% else %}
      raw = Pointer(UInt8).malloc(total_bytes)
      magic = MAGIC
      w_u32 = @width.to_u32
      d_u32 = @depth.to_u32
      tot = @total
      Intrinsics.memcpy(raw.as(Void*), pointerof(magic).as(Void*), 4_u64, false)
      Intrinsics.memcpy((raw + 4).as(Void*), pointerof(w_u32).as(Void*), 4_u64, false)
      Intrinsics.memcpy((raw + 8).as(Void*), pointerof(d_u32).as(Void*), 4_u64, false)
      Intrinsics.memcpy((raw + 12).as(Void*), pointerof(tot).as(Void*), 8_u64, false)
      Intrinsics.memcpy((raw + HEADER_SIZE).as(Void*), @table.to_unsafe.as(Void*), table_bytes, false)
      Bytes.new(raw, total_bytes)
    {% end %}
  end

  # Deserializes a `"CMS1"` binary payload produced by `#serialize`.
  # Raises `CountMinSketch::Error` on truncated, corrupted, or invalid payloads.
  def self.deserialize(bytes : Bytes) : CountMinSketch
    if bytes.size < HEADER_SIZE
      raise Error.new("Truncated CountMinSketch payload: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
    end

    magic = 0_u32
    width = 0_u32
    depth = 0_u32
    total = 0_u64
    {% if flag?(:big_endian) %}
      io = IO::Memory.new(bytes, writable: false)
      magic = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      width = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      depth = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      total = io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
    {% else %}
      ptr = bytes.to_unsafe
      Intrinsics.memcpy(pointerof(magic).as(Void*), ptr.as(Void*), 4_u64, false)
      Intrinsics.memcpy(pointerof(width).as(Void*), (ptr + 4).as(Void*), 4_u64, false)
      Intrinsics.memcpy(pointerof(depth).as(Void*), (ptr + 8).as(Void*), 4_u64, false)
      Intrinsics.memcpy(pointerof(total).as(Void*), (ptr + 12).as(Void*), 8_u64, false)
    {% end %}

    raise Error.new("Invalid CountMinSketch magic: 0x#{magic.to_s(16)}") unless magic == MAGIC

    if width == 0_u32 || depth == 0_u32
      raise Error.new("Invalid CountMinSketch dimensions: #{width}x#{depth}")
    end

    cells = width.to_u64 * depth.to_u64
    if cells > Int32::MAX.to_u64
      raise Error.new("CountMinSketch table dimensions exceed maximum size")
    end

    expected_size = HEADER_SIZE.to_u64 + cells * 8_u64
    unless bytes.size.to_u64 == expected_size
      raise Error.new("Invalid CountMinSketch payload size: expected #{expected_size} bytes, got #{bytes.size}")
    end

    n = cells.to_i32
    table = {% if flag?(:big_endian) %}
              io_body = IO::Memory.new(bytes + HEADER_SIZE, writable: false)
              Slice(UInt64).new(n) do
                io_body.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
              end
            {% else %}
              buf = Pointer(UInt64).malloc(n)
              Intrinsics.memcpy(buf.as(Void*), (bytes.to_unsafe + HEADER_SIZE).as(Void*), cells * 8_u64, false)
              Slice(UInt64).new(buf, n)
            {% end %}
    new(width.to_i32, depth.to_i32, table, total)
  end

  # :nodoc:
  # Computes `{XXHash64.hash_u64(value, 0_u64), XXHash64.hash_u64(value, SEED_2)}`
  # sharing the input round and interleaving both avalanches for ILP.
  @[AlwaysInline]
  protected def self.hash_u64_pair(value : UInt64) : {UInt64, UInt64}
    p1 = XXHash::XXHash64::PRIME64_1
    p2 = XXHash::XXHash64::PRIME64_2
    p3 = XXHash::XXHash64::PRIME64_3
    p4 = XXHash::XXHash64::PRIME64_4
    p5 = XXHash::XXHash64::PRIME64_5

    k1 = value &* p2
    k1 = ((k1 << 31) | (k1 >> 33)) &* p1

    h1 = (p5 &+ 8_u64) ^ k1
    h2 = ((SEED_2 &+ p5) &+ 8_u64) ^ k1

    h1 = (((h1 << 27) | (h1 >> 37)) &* p1) &+ p4
    h2 = (((h2 << 27) | (h2 >> 37)) &* p1) &+ p4

    h1 ^= h1 >> 33
    h2 ^= h2 >> 33
    h1 &*= p2
    h2 &*= p2
    h1 ^= h1 >> 29
    h2 ^= h2 >> 29
    h1 &*= p3
    h2 &*= p3
    h1 ^= h1 >> 32
    h2 ^= h2 >> 32

    {h1, h2}
  end

  # :nodoc:
  # Computes `{XXHash.hash64(bytes, 0_u64), XXHash.hash64(bytes, SEED_2)}`.
  # For short keys (< 32 bytes), reads input bytes once and shares each input
  # round between both hash states while interleaving the two chains for ILP.
  @[AlwaysInline]
  protected def self.hash_pair(bytes : Bytes) : {UInt64, UInt64}
    len = bytes.size
    if len >= 32
      return {XXHash.hash64(bytes, 0_u64), XXHash.hash64(bytes, SEED_2)}
    end

    p1 = XXHash::XXHash64::PRIME64_1
    p2 = XXHash::XXHash64::PRIME64_2
    p3 = XXHash::XXHash64::PRIME64_3
    p4 = XXHash::XXHash64::PRIME64_4
    p5 = XXHash::XXHash64::PRIME64_5

    ptr = bytes.to_unsafe
    cur = ptr
    end_ptr = ptr + len
    len_u64 = len.to_u64!

    h1 = p5 &+ len_u64
    h2 = (SEED_2 &+ p5) &+ len_u64

    while cur + 8 <= end_ptr
      w = 0_u64
      {% if flag?(:big_endian) %}
        w = cur[0].to_u64 | (cur[1].to_u64 << 8) | (cur[2].to_u64 << 16) | (cur[3].to_u64 << 24) |
            (cur[4].to_u64 << 32) | (cur[5].to_u64 << 40) | (cur[6].to_u64 << 48) | (cur[7].to_u64 << 56)
      {% else %}
        Intrinsics.memcpy(pointerof(w).as(Void*), cur.as(Void*), 8_u64, false)
      {% end %}
      k1 = w &* p2
      k1 = ((k1 << 31) | (k1 >> 33)) &* p1
      h1 ^= k1
      h2 ^= k1
      h1 = (((h1 << 27) | (h1 >> 37)) &* p1) &+ p4
      h2 = (((h2 << 27) | (h2 >> 37)) &* p1) &+ p4
      cur += 8
    end

    if cur + 4 <= end_ptr
      w32 = 0_u32
      {% if flag?(:big_endian) %}
        w32 = cur[0].to_u32 | (cur[1].to_u32 << 8) | (cur[2].to_u32 << 16) | (cur[3].to_u32 << 24)
      {% else %}
        Intrinsics.memcpy(pointerof(w32).as(Void*), cur.as(Void*), 4_u64, false)
      {% end %}
      k32 = w32.to_u64 &* p1
      h1 ^= k32
      h2 ^= k32
      h1 = (((h1 << 23) | (h1 >> 41)) &* p2) &+ p3
      h2 = (((h2 << 23) | (h2 >> 41)) &* p2) &+ p3
      cur += 4
    end

    while cur < end_ptr
      kb = cur.value.to_u64 &* p5
      h1 ^= kb
      h2 ^= kb
      h1 = ((h1 << 11) | (h1 >> 53)) &* p1
      h2 = ((h2 << 11) | (h2 >> 53)) &* p1
      cur += 1
    end

    h1 ^= h1 >> 33
    h2 ^= h2 >> 33
    h1 &*= p2
    h2 &*= p2
    h1 ^= h1 >> 29
    h2 ^= h2 >> 29
    h1 &*= p3
    h2 &*= p3
    h1 ^= h1 >> 32
    h2 ^= h2 >> 32

    {h1, h2}
  end
end
