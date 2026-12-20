module ktxview_test::pack_test @test;
import ktxview::pack, ktxview::doc, ktxview::layers;
import ktxview_test::fixtures;
import ktx::container, ktx::vk;
import image, image::png;
import std::core::string;
import std::io::file, std::io::path;

macro String write_png(String dir, String name, uint w, uint h, char[] rgba)
{
	String full = string::tformat("%s/%s", dir, name);
	image::Image img = { .width = w, .height = h, .bit_depth = 8, .format = RGBA, .pixels = rgba };
	png::tsave_file(&img, full)!!;
	return full;
}

fn void single_png_packs_to_exact_rgba8() => @pool()
{
	String dir = fixtures::scratch_dir("pack-rgba8");
	defer (void)path::rmtree(path::tnew(dir)!!);

	char[] pixels = fixtures::basecolor_height(tmem, 16, 16);
	String src = write_png(dir, "albedo.png", 16, 16, pixels);
	String dst = string::tformat("%s/albedo.ktx2", dir);

	test::eq(pack::run({ "-o", dst, src }), 0);

	doc::Document d = doc::open(mem, dst)!!;
	defer d.free();
	test::eq(d.width, 16u);
	test::eq(d.height, 16u);
	test::eq(d.levels, 1u);
	test::eq(d.layers, 1u);
	test::eq(d.faces, 1u);
	test::eq(d.info.vk_format, vk::R8G8B8A8_SRGB);
	test::eq(d.info.scheme, container::Scheme.ZSTD.ordinal);
	test::eq(d.image(0, 0, 0)!!, pixels);
}

fn void bc7_mipmap_and_compression_schemes() => @pool()
{
	String dir = fixtures::scratch_dir("pack-bc7");
	defer (void)path::rmtree(path::tnew(dir)!!);

	char[] pixels = fixtures::basecolor_height(tmem, 16, 16);
	String src = write_png(dir, "in.png", 16, 16, pixels);
	String raw_out = string::tformat("%s/raw.ktx2", dir);
	String zlib_out = string::tformat("%s/zlib.ktx2", dir);
	String zstd_out = string::tformat("%s/zstd.ktx2", dir);

	test::eq(pack::run({ "--format=bc7-srgb", "-m", "--raw", "-o", raw_out, src }), 0);
	doc::Document raw = doc::open(mem, raw_out)!!;
	defer raw.free();
	test::eq(raw.levels, 5u);
	test::eq(raw.info.vk_format, vk::BC7_SRGB);
	test::eq(raw.info.scheme, container::Scheme.NONE.ordinal);
	test::eq(raw.image(0, 0, 0)!!.len, (sz)16 * 16 * 4);

	test::eq(pack::run({ "-f", "rgba8", "--zlib", "-o", zlib_out, src }), 0);
	doc::Document zl = doc::open(mem, zlib_out)!!;
	defer zl.free();
	test::eq(zl.info.scheme, container::Scheme.ZLIB.ordinal);
	test::eq(zl.image(0, 0, 0)!!, pixels);

	test::eq(pack::run({ "-f", "rgba8", "--zstd", "1", "-o", zstd_out, src }), 0);
	doc::Document zs = doc::open(mem, zstd_out)!!;
	defer zs.free();
	test::eq(zs.info.scheme, container::Scheme.ZSTD.ordinal);
	test::eq(zs.image(0, 0, 0)!!, pixels);
}

fn void two_layer_uastc_material_with_kv_metadata() => @pool()
{
	String dir = fixtures::scratch_dir("pack-uastc");
	defer (void)path::rmtree(path::tnew(dir)!!);

	String p0 = write_png(dir, "l0.png", 16, 16, fixtures::basecolor_height(tmem, 16, 16));
	String p1 = write_png(dir, "l1.png", 16, 16, fixtures::normal_roughness(tmem, 16, 16));
	String dst = string::tformat("%s/mat.ktx2", dir);
	String layers_kv = string::tformat("%s=%s", layers::KEY, fixtures::LAYERS);

	test::eq(pack::run({
		"--format", "uastc-linear",
		"--mipmap",
		"--srgb-layers", "0",
		"--normal-layers", "1",
		"--kv", layers_kv,
		"--kv", "custom.tag=hello",
		"--kv", "empty.val=",
		"-o", dst,
		p0, p1,
	}), 0);

	doc::Document d = doc::open(mem, dst)!!;
	defer d.free();
	test::eq(d.layers, 2u);
	test::eq(d.levels, 5u);
	test::eq(d.codec, doc::Codec.BASIS);
	test::eq(d.is_material(), true);
	test::eq(d.info.text(layers::KEY)!!, fixtures::LAYERS);
	test::eq(d.info.text("custom.tag")!!, "hello");
	test::eq(d.info.text("empty.val")!!, "");
	test::eq(d.image(0, 0, 0)!!.len, (sz)16 * 16 * 4);
	test::eq(d.image(0, 1, 0)!!.len, (sz)16 * 16 * 4);
}

fn void cubemap_packs_six_square_faces() => @pool()
{
	String dir = fixtures::scratch_dir("pack-cube");
	defer (void)path::rmtree(path::tnew(dir)!!);

	String[6] paths;
	for (uint f = 0; f < 6; f++)
	{
		paths[f] = write_png(dir, string::tformat("f%d.png", f), 8, 8, fixtures::face_colour(tmem, 8, f));
	}
	String dst = string::tformat("%s/cube.ktx2", dir);

	test::eq(pack::run({ "--cube", "-f", "rgba8", "-o", dst,
		paths[0], paths[1], paths[2], paths[3], paths[4], paths[5] }), 0);

	doc::Document d = doc::open(mem, dst)!!;
	defer d.free();
	test::eq(d.faces, 6u);
	test::eq(d.layers, 1u);
	for (uint f = 0; f < 6; f++)
	{
		char[] got = d.image(0, 0, f)!!;
		char[4] want = { (char)(f * 40), (char)(255 - f * 40), 100, 200 };
		char[4] first = got[0:4];
		test::eq(first, want);
	}
}

fn void double_dash_allows_leading_dash_filename() => @pool()
{
	String dir = fixtures::scratch_dir("pack-dash");
	defer (void)path::rmtree(path::tnew(dir)!!);

	char[] pixels = fixtures::basecolor_height(tmem, 8, 8);
	String src = write_png(dir, "ok.png", 8, 8, pixels);
	String dst = string::tformat("%s/out.ktx2", dir);
	// Confirm parse_args accepts "--" before a dash-prefixed input path.
	pack::PackOptions opts = pack::parse_args(mem, { "-o", dst, "--", "-leading.png" })!!;
	defer opts.free();
	test::eq(opts.inputs.len(), (sz)1);
	test::eq(opts.inputs[0], "-leading.png");
	test::eq(pack::run({ "-o", dst, "--", src }), 0);
}

fn void invalid_options_and_inputs_fail_cleanly() => @pool()
{
	test::@error(pack::parse_args(mem, { "--help" }), pack::HELP_REQUESTED);
	test::@error(pack::parse_args(mem, { "-h" }), pack::HELP_REQUESTED);
	test::@error(pack::parse_args(mem, { "--mipmap=yes", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "-o", "a.ktx2" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--unknown", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--raw", "--zlib", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--cube", "-o", "a.ktx2", "a.png", "b.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--quality", "101", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--effort", "-1", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--zstd", "0", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--srgb-layers", "1", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--kv", "noequals", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);
	test::@error(pack::parse_args(mem, { "--kv", "=value", "-o", "a.ktx2", "a.png" }), pack::BAD_ARGUMENTS);

	String dir = fixtures::scratch_dir("pack-bad");
	defer (void)path::rmtree(path::tnew(dir)!!);
	String p8 = write_png(dir, "a.png", 8, 8, fixtures::basecolor_height(tmem, 8, 8));
	String p16 = write_png(dir, "b.png", 16, 8, fixtures::basecolor_height(tmem, 16, 8));
	String txt = string::tformat("%s/not_img.png", dir);
	file::save(txt, "not an image")!!;
	String out = string::tformat("%s/out.ktx2", dir);

	test::eq(pack::run({ "-o", out, p8, p16 }), 1);
	test::eq(pack::run({ "-f", "uastc", "--raw", "-o", out, p8 }), 1);
	test::eq(pack::run({ "-f", "bogus", "-o", out, p8 }), 1);
	test::eq(pack::run({ "-o", out, txt }), 1);
	test::eq(pack::run({ "--cube", "-o", out, p16, p16, p16, p16, p16, p16 }), 1);
}
