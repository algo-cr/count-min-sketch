require "math"
require "xxhash"

# Mergeable Count-Min Sketch (Cormode & Muthukrishnan, 2005) for sub-linear
# streaming frequency estimation.
#
# Guarantees that for any item `x`, `estimate(x) >= true_count(x)` and, with
# probability at least `1 - delta`, `estimate(x) <= true_count(x) + epsilon * total`.
class CountMinSketch
  VERSION     = "0.1.0"
  MAGIC       =        0x434D_5331_u32 # "CMS1"
  HEADER_SIZE =                     20
  SEED_2      = 0x9E3779B185EBCA87_u64

  # Raised when deserializing an invalid or corrupted `"CMS1"` payload.
  class Error < Exception
  end

  getter width : Int32
  getter depth : Int32
  getter total : UInt64 = 0_u64
  getter table : Slice(UInt64)

  def initialize(@width : Int32, @depth : Int32, table : Slice(UInt64)? = nil, @total : UInt64 = 0_u64)
    raise ArgumentError.new("CountMinSketch width must be > 0") if @width <= 0
    raise ArgumentError.new("CountMinSketch depth must be > 0") if @depth <= 0
    cell_count = @width.to_i64 * @depth.to_i64
    raise ArgumentError.new("CountMinSketch table dimensions overflow Int32") if cell_count > Int32::MAX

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

  def add_hash(h1 : UInt64, h2 : UInt64, count : UInt64 = 1_u64) : Nil
    return if count == 0_u64
    step = h2 | 1_u64
    w = @width.to_u64
    row_off = 0
    @depth.times do |r|
      col = ((h1 &+ r.to_u64 &* step) % w).to_i32
      @table[row_off + col] &+= count
      row_off += @width
    end
    @total &+= count
  end

  def add(bytes : Bytes, count : UInt64 = 1_u64) : Nil
    h1 = XXHash.hash64(bytes, 0_u64)
    h2 = XXHash.hash64(bytes, SEED_2)
    add_hash(h1, h2, count)
  end

  def add(value : String, count : UInt64 = 1_u64) : Nil
    add(value.to_slice, count)
  end

  def add(value : Int64, count : UInt64 = 1_u64) : Nil
    bits = value.to_u64!
    h1 = XXHash::XXHash64.hash_u64(bits, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(bits, SEED_2)
    add_hash(h1, h2, count)
  end

  def add(value : UInt64, count : UInt64 = 1_u64) : Nil
    h1 = XXHash::XXHash64.hash_u64(value, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(value, SEED_2)
    add_hash(h1, h2, count)
  end

  def add(value : Float64, count : UInt64 = 1_u64) : Nil
    bits = value.unsafe_as(UInt64)
    h1 = XXHash::XXHash64.hash_u64(bits, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(bits, SEED_2)
    add_hash(h1, h2, count)
  end

  def add(value : Bool, count : UInt64 = 1_u64) : Nil
    v = value ? 1_u8 : 0_u8
    add(Bytes.new(pointerof(v), 1), count)
  end

  def estimate_hash(h1 : UInt64, h2 : UInt64) : UInt64
    step = h2 | 1_u64
    w = @width.to_u64
    min_val = UInt64::MAX
    row_off = 0
    @depth.times do |r|
      col = ((h1 &+ r.to_u64 &* step) % w).to_i32
      v = @table[row_off + col]
      min_val = v if v < min_val
      row_off += @width
    end
    min_val
  end

  def estimate(bytes : Bytes) : UInt64
    h1 = XXHash.hash64(bytes, 0_u64)
    h2 = XXHash.hash64(bytes, SEED_2)
    estimate_hash(h1, h2)
  end

  def estimate(value : String) : UInt64
    estimate(value.to_slice)
  end

  def estimate(value : Int64) : UInt64
    bits = value.to_u64!
    h1 = XXHash::XXHash64.hash_u64(bits, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(bits, SEED_2)
    estimate_hash(h1, h2)
  end

  def estimate(value : UInt64) : UInt64
    h1 = XXHash::XXHash64.hash_u64(value, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(value, SEED_2)
    estimate_hash(h1, h2)
  end

  def estimate(value : Float64) : UInt64
    bits = value.unsafe_as(UInt64)
    h1 = XXHash::XXHash64.hash_u64(bits, 0_u64)
    h2 = XXHash::XXHash64.hash_u64(bits, SEED_2)
    estimate_hash(h1, h2)
  end

  def estimate(value : Bool) : UInt64
    v = value ? 1_u8 : 0_u8
    estimate(Bytes.new(pointerof(v), 1))
  end

  def merge(other : CountMinSketch) : self
    unless @width == other.width && @depth == other.depth
      raise ArgumentError.new("Cannot merge CountMinSketch of (#{other.width}x#{other.depth}) into (#{@width}x#{@depth})")
    end
    @table.size.times do |i|
      @table[i] &+= other.table[i]
    end
    @total &+= other.total
    self
  end

  def clear : Nil
    @table.fill(0_u64)
    @total = 0_u64
  end

  def empty? : Bool
    @total == 0_u64
  end

  def dup : CountMinSketch
    CountMinSketch.new(@width, @depth, @table.dup, @total)
  end

  def ==(other : CountMinSketch) : Bool
    @width == other.width && @depth == other.depth && @total == other.total && @table == other.table
  end

  # Binary encoding (`"CMS1"`):
  # `[MAGIC:u32][width:u32][depth:u32][total:u64]([counter:u64] * width * depth)`
  def serialize : Bytes
    io = IO::Memory.new(HEADER_SIZE + @table.size * sizeof(UInt64))
    io.write_bytes(MAGIC, IO::ByteFormat::LittleEndian)
    io.write_bytes(@width.to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(@depth.to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(@total, IO::ByteFormat::LittleEndian)
    @table.each do |v|
      io.write_bytes(v, IO::ByteFormat::LittleEndian)
    end
    io.to_slice
  end

  def self.deserialize(bytes : Bytes) : CountMinSketch
    if bytes.size < HEADER_SIZE
      raise Error.new("Truncated CountMinSketch payload: expected at least #{HEADER_SIZE} bytes, got #{bytes.size}")
    end

    io = IO::Memory.new(bytes, writable: false)
    magic = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    raise Error.new("Invalid CountMinSketch magic: 0x#{magic.to_s(16)}") unless magic == MAGIC

    width = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    depth = io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    total = io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)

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

    table = Slice(UInt64).new(cells.to_i32) do
      io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
    end
    new(width.to_i32, depth.to_i32, table, total)
  end
end
