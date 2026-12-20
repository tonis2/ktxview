<*
 Command-line packing of PNG/JPEG images into KTX2 textures.

 Supports both GPU/uncompressed VkFormat outputs via `ktx::container` and
 Basis outputs (`etc1s`, `uastc`, and their `-linear` variants) via
 `ktx::basis`. Multiple inputs become array layers, or the six faces
 (+X -X +Y -Y +Z -Z) of a cubemap with `--cube`.
*>
module ktxview::pack;
import ktx::container, ktx::vk, ktx::mipgen, ktx::basis, ktx::codec;
import image, image::png, image::jpeg;
import std::collections::list;
import std::core::string;
import std::io, std::io::file;

<* Help text printed by `ktxview pack --help`. *>
const String USAGE = `usage: ktxview pack [options] -o <output.ktx2> <input.png|jpg> [more inputs]

Packs PNG or JPEG images into a KTX2 texture. Multiple inputs become array
layers, or the six faces (+X -X +Y -Y +Z -Z) of a cubemap with --cube.

options:
  -f, --format <name>       target format (see 'ktxview formats'), default rgba8-srgb
                            etc1s, etc1s-linear, uastc, uastc-linear use Basis encoding
  -m, --mipmap              generate a full mip chain
  -n, --normal-map          inputs are normal maps: mips are renormalized
      --srgb-layers <list>  layers whose colour is sRGB in a linear format (e.g. 0)
      --normal-layers <list>  only these layers are normal maps (e.g. 1,2)
      --kv <key=value>      write a metadata entry (text, NUL added; repeatable)
  -c, --cube                treat 6 square inputs as cubemap faces
      --quality <0-100>     etc1s/uastc encode quality (default 90)
      --effort <0-10>       etc1s/uastc encode effort (default 2)
      --zstd <1-22>         Zstd supercompression level (default 3)
      --zlib                ZLIB supercompression instead of Zstd
      --raw                 no supercompression
  -o, --output <path>       output file (required)
  -h, --help                this help`;

<* Excuses returned by argument parsing, input loading and packing. *>
excuse HELP_REQUESTED, BAD_ARGUMENTS, UNSUPPORTED_INPUT, INPUT_MISMATCH;

<* Supercompression requested for non-Basis outputs. *>
enum SchemeChoice : char
{
	DEFAULT,
	RAW,
	ZLIB,
	ZSTD,
}

<* Parsed `ktxview pack` options. String fields borrow from `args`; `kv` values are owned. *>
struct PackOptions
{
	Allocator allocator;
	String format_name;
	String output;
	List {String} inputs;
	List {container::KvPair} kv;
	bool mipmap;
	bool normal_map;
	bool cube;
	SchemeChoice scheme;
	int zstd_level;
	int quality;
	int effort;
	String srgb_layers;
	String normal_layers;
}

<* Details of a written KTX2 file. String fields are static or borrowed from `opts`. *>
struct Summary
{
	String output;
	String format_name;
	String scheme_name;
	uint width;
	uint height;
	uint levels;
	uint count;
	bool cube;
}

<*
 Initialize options with defaults.

 @param [&inout] allocator : "Owns `inputs` and `kv` entries"
*>
fn void PackOptions.init(&self, Allocator allocator)
{
	*self = {
		.allocator = allocator,
		.format_name = "rgba8-srgb",
		.quality = 90,
		.effort = 2,
	};
	self.inputs.init(allocator);
	self.kv.init(allocator);
}

<* Release memory owned by `inputs` and `kv`. *>
fn void PackOptions.free(&self)
{
	if (!self.allocator) return;
	foreach (pair : self.kv)
	{
		if (pair.value.len) alloc::free(self.allocator, pair.value.ptr);
	}
	self.kv.free();
	self.inputs.free();
	*self = {};
}

<*
 Entry point for `ktxview pack`.

 @param [in] args : "Arguments after the `pack` subcommand"
 @return "Process exit status: 0 on success, 1 on error"
*>
fn int run(String[] args)
{
	PackOptions? parsed = parse_args(mem, args);
	if (catch err = parsed)
	{
		if (err == HELP_REQUESTED)
		{
			io::printn(USAGE);
			return 0;
		}
		io::printn(USAGE);
		return 1;
	}
	PackOptions opts = parsed;
	defer opts.free();

	Summary? done = pack(&opts);
	if (catch err = done)
	{
		if (err != BAD_ARGUMENTS) io::eprintfn("ktxview pack: failed (%s)", err);
		return 1;
	}
	io::printfn("wrote %s: %s %dx%d, %d level%s, %d %s, %s",
		done.output, done.format_name, done.width, done.height,
		done.levels, done.levels == 1 ? "" : "s",
		done.count, done.cube ? "faces" : "layer(s)", done.scheme_name);
	return 0;
}

<* Print every encodable format alias and Basis target. *>
fn void print_formats()
{
	io::printn("encodable formats (aliases):");
	foreach (a : codec::ALIASES)
	{
		io::printfn("  %-12s -> %s", a.alias_name, vk::name(a.format));
	}
	io::printn("basis formats (transcode at load; '-linear' for non-colour data):");
	io::printn("  etc1s        -> ETC1S + BasisLZ  (smallest; codebook-based)");
	io::printn("  uastc        -> UASTC 4x4 + Zstd (higher quality; larger)");
}

<*
 Parse arguments for `ktxview pack`.

 @param [&inout] allocator : "Owns `inputs` and allocated `kv` values"
 @param [in] args : "Arguments after `pack`; string fields borrow from this slice"
 @return "Parsed options; release with `free()`"
 @return? HELP_REQUESTED, BAD_ARGUMENTS
*>
fn PackOptions? parse_args(Allocator allocator, String[] args)
{
	PackOptions opts;
	opts.init(allocator);
	defer (catch err) opts.free();

	bool after_dd;
	for (sz i = 0; i < args.len; i++)
	{
		String arg = args[i];
		if (!after_dd && arg == "--")
		{
			after_dd = true;
			continue;
		}
		if (after_dd || !arg.starts_with("-") || arg == "-")
		{
			opts.inputs.push(arg);
			continue;
		}

		String flag = arg;
		String inline_val;
		bool has_inline;
		if (arg.starts_with("--"))
		{
			if (try eq = arg.index_of_char('='))
			{
				flag = arg[:eq];
				inline_val = arg[eq + 1..];
				has_inline = true;
			}
		}

		switch (flag)
		{
			case "-h":
			case "--help":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				return HELP_REQUESTED~;
			case "-m":
			case "--mipmap":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				opts.mipmap = true;
			case "-n":
			case "--normal-map":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				opts.normal_map = true;
			case "-c":
			case "--cube":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				opts.cube = true;
			case "--zlib":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				if (opts.scheme != DEFAULT) return bad_arg("conflicting compression flags")~;
				opts.scheme = ZLIB;
			case "--raw":
				if (has_inline) return bad_arg("unexpected value for %s", flag)~;
				if (opts.scheme != DEFAULT) return bad_arg("conflicting compression flags")~;
				opts.scheme = RAW;
			case "-f":
			case "--format":
				opts.format_name = take_value(args, &i, flag, has_inline, inline_val)!;
			case "-o":
			case "--output":
				opts.output = take_value(args, &i, flag, has_inline, inline_val)!;
			case "--srgb-layers":
				opts.srgb_layers = take_value(args, &i, flag, has_inline, inline_val)!;
			case "--normal-layers":
				opts.normal_layers = take_value(args, &i, flag, has_inline, inline_val)!;
			case "--kv":
				String text = take_value(args, &i, flag, has_inline, inline_val)!;
				opts.kv.push(parse_kv(allocator, text)!);
			case "--quality":
				String raw = take_value(args, &i, flag, has_inline, inline_val)!;
				opts.quality = parse_range(raw, 0, 100, flag)!;
			case "--effort":
				String raw = take_value(args, &i, flag, has_inline, inline_val)!;
				opts.effort = parse_range(raw, 0, 10, flag)!;
			case "--zstd":
				if (opts.scheme != DEFAULT) return bad_arg("conflicting compression flags")~;
				String raw = take_value(args, &i, flag, has_inline, inline_val)!;
				opts.zstd_level = parse_range(raw, 1, 22, flag)!;
				opts.scheme = ZSTD;
			default:
				return bad_arg("unknown option '%s'", flag)~;
		}
	}

	validate_options(&opts)!;
	return opts;
}

<*
 Validate options and write the KTX2 file described by `opts`.

 @param [&in] opts : "Must have output, inputs and valid ranges"
 @return "Summary of the written file"
 @return? BAD_ARGUMENTS, UNSUPPORTED_INPUT, INPUT_MISMATCH, codec::parse_format!, codec::encode_image!, basis::encode!, container::create!, container::write_file!, load_image!, file::save!
*>
fn Summary? pack(PackOptions* opts) => @pool()
{
	validate_options(opts)!;

	uint bfmt;
	bool bsrgb;
	bool is_basis = codec::is_basis_format(opts.format_name, &bfmt, &bsrgb);
	uint format;
	vk::FormatInfo fi;
	if (is_basis)
	{
		if (opts.scheme != DEFAULT) return bad_arg("--zstd/--zlib/--raw do not apply to %s", opts.format_name)~;
	}
	else
	{
		uint? parsed = codec::parse_format(opts.format_name);
		if (catch parsed) return bad_arg("unknown format '%s' (try 'ktxview formats')", opts.format_name)~;
		format = parsed;
		fi = vk::info(format)!!;
	}

	String[] inputs = opts.inputs.array_view();
	image::Image[] images = alloc::new_array(tmem, image::Image, inputs.len);
	foreach (i, path : inputs)
	{
		images[i] = load_image(tmem, path)!;
		if (images[i].width != images[0].width || images[i].height != images[0].height)
		{
			io::eprintfn("ktxview pack: %s is %dx%d, expected %dx%d",
				path, images[i].width, images[i].height, images[0].width, images[0].height);
			return INPUT_MISMATCH~;
		}
	}

	uint w = images[0].width;
	uint h = images[0].height;
	if (opts.cube && w != h) return bad_arg("--cube inputs must be square, got %dx%d", w, h)~;
	uint levels = opts.mipmap ? mipgen::chain_length(w, h) : 1;
	bool srgb = is_basis ? bsrgb : fi.srgb;
	mipgen::Options[] mips = layer_mips(tmem, inputs.len, srgb, opts.normal_map, opts.srgb_layers, opts.normal_layers);

	if (is_basis)
	{
		char[][] pixels = alloc::new_array(tmem, char[], inputs.len);
		foreach (i, img : images) pixels[i] = img.pixels;
		basis::TexType type = opts.cube
			? basis::TexType.CUBE
			: (inputs.len > 1 ? basis::TexType.ARRAY : basis::TexType.D2);
		basis::EncodeOptions bopts = {
			.quality = opts.quality,
			.effort = opts.effort,
			.srgb = bsrgb,
			.mipmaps = opts.mipmap,
			.image_mips = mips,
			.kv = opts.kv.array_view(),
		};
		char[] ktx2 = basis::encode(tmem, bfmt, pixels, w, h, type, bopts)!;
		file::save(opts.output, ktx2)!;
		return (Summary){
			.output = opts.output,
			.format_name = opts.format_name,
			.scheme_name = bfmt == basis::UASTC_4X4 ? "zstd" : "BasisLZ",
			.width = w,
			.height = h,
			.levels = levels,
			.count = (uint)inputs.len,
			.cube = opts.cube,
		};
	}

	container::Scheme scheme = container::Scheme.ZSTD;
	if (opts.scheme == RAW) scheme = container::Scheme.NONE;
	if (opts.scheme == ZLIB) scheme = container::Scheme.ZLIB;

	container::Texture tex = container::create(tmem, {
		.vk_format = format,
		.width = w,
		.height = h,
		.face_count = opts.cube ? 6 : 1,
		.layer_count = (!opts.cube && inputs.len > 1) ? (uint)inputs.len : 0,
		.level_count = levels,
	})!;
	foreach (pair : opts.kv) tex.kv_set(pair.key, pair.value);

	foreach (i, img : images)
	{
		uint layer = opts.cube ? 0 : (uint)i;
		uint face = opts.cube ? (uint)i : 0;
		char[] rgba = img.pixels;
		uint lw = w;
		uint lh = h;
		for (uint l = 0; l < levels; l++)
		{
			if (l > 0)
			{
				rgba = mipgen::next_level(tmem, rgba, lw, lh, mips[i]);
				lw = max(lw >> 1, 1u);
				lh = max(lh >> 1, 1u);
			}
			char[] encoded = codec::encode_image(tmem, format, rgba, lw, lh)!;
			tex.set_image(l, layer, face, encoded)!;
		}
	}

	container::write_file(&tex, opts.output, { .scheme = scheme, .zstd_level = opts.zstd_level })!;
	String scheme_name = scheme == container::Scheme.NONE ? "uncompressed" : (scheme == container::Scheme.ZSTD ? "zstd" : "zlib");
	return (Summary){
		.output = opts.output,
		.format_name = fi.name,
		.scheme_name = scheme_name,
		.width = w,
		.height = h,
		.levels = levels,
		.count = (uint)inputs.len,
		.cube = opts.cube,
	};
}

<*
 Load an 8-bit PNG or JPEG detected by magic bytes and expand it to RGBA8.

 @param [&inout] allocator : "Owns the returned pixel buffer"
 @param [in] path : "Path to a PNG or JPEG file"
 @return "RGBA8 image owned by `allocator`"
 @return? UNSUPPORTED_INPUT, file::load!, png::load_bytes!, jpeg::load_bytes!
*>
fn image::Image? load_image(Allocator allocator, String path)
{
	char[] data = file::load(tmem, path)!;
	image::Image img;
	if (data.len >= 8 && data[:4] == (char[4]){ 0x89, 'P', 'N', 'G' })
	{
		img = png::load_bytes(data, tmem)!;
	}
	else if (data.len >= 4 && data[0] == 0xFF && data[1] == 0xD8)
	{
		img = jpeg::load_bytes(data, tmem)!;
	}
	else
	{
		return UNSUPPORTED_INPUT~;
	}
	if (img.bit_depth != 8) return UNSUPPORTED_INPUT~;
	return {
		.width = img.width,
		.height = img.height,
		.bit_depth = 8,
		.format = RGBA,
		.pixels = img.to_rgba(allocator),
		.allocator = allocator,
	};
}

fn void? validate_options(PackOptions* opts) @local
{
	sz count = opts.inputs.len();
	if (!opts.output.len || count == 0) return bad_arg("need at least one input and -o <output>")~;
	if (opts.cube && count != 6) return bad_arg("--cube needs exactly 6 inputs, got %d", count)~;
	if (opts.quality < 0 || opts.quality > 100) return bad_arg("--quality must be in 0..100")~;
	if (opts.effort < 0 || opts.effort > 10) return bad_arg("--effort must be in 0..10")~;
	if (opts.scheme == ZSTD && (opts.zstd_level < 1 || opts.zstd_level > 22)) return bad_arg("--zstd must be in 1..22")~;
	if (!layer_list_ok(opts.srgb_layers, count) || !layer_list_ok(opts.normal_layers, count))
	{
		return bad_arg("layer lists must be comma-separated indices below %d", count)~;
	}
}

fn String? take_value(String[] args, sz* i, String flag, bool has_inline, String inline_val) @local
{
	if (has_inline) return inline_val;
	if (*i + 1 >= args.len) return bad_arg("missing value for %s", flag)~;
	return args[++(*i)];
}

fn int? parse_range(String raw, int lo, int hi, String flag) @local
{
	int? v = raw.to_int();
	if (catch v) return bad_arg("invalid integer '%s' for %s", raw, flag)~;
	if (v < lo || v > hi) return bad_arg("%s must be in %d..%d, got %d", flag, lo, hi, v)~;
	return v;
}

fn container::KvPair? parse_kv(Allocator allocator, String text) @local
{
	sz? eq = text.index_of_char('=');
	if (catch eq) return bad_arg("--kv takes key=value")~;
	if (eq == 0) return bad_arg("--kv takes key=value")~;
	String rest = text[eq + 1..];
	char[] value = alloc::new_array(allocator, char, rest.len + 1);
	if (rest.len) value[:rest.len] = rest[..];
	return { text[:eq], value };
}

fn bool layer_list_ok(String list, sz count) @local => @pool()
{
	if (!list.len) return true;
	foreach (part : list.tsplit(","))
	{
		int? index = part.trim().to_int();
		if (catch index) return false;
		if (index < 0 || index >= count) return false;
	}
	return true;
}

fn bool listed(String list, sz index) @local => @pool()
{
	if (!list.len) return false;
	foreach (part : list.tsplit(","))
	{
		if ((part.trim().to_int() ?? -1) == (int)index) return true;
	}
	return false;
}

fn mipgen::Options[] layer_mips(Allocator allocator, sz count, bool srgb, bool normal_map, String srgb_layers, String normal_layers) @local
{
	mipgen::Options[] mips = alloc::new_array(allocator, mipgen::Options, count);
	foreach (i, &m : mips)
	{
		*m = {
			.srgb = srgb || listed(srgb_layers, i),
			.renormalize = normal_map || listed(normal_layers, i),
		};
	}
	return mips;
}

fn fault bad_arg(String fmt, args...) @local
{
	io::eprintf("ktxview pack: ");
	io::eprintfn(fmt, ...args);
	return BAD_ARGUMENTS;
}
