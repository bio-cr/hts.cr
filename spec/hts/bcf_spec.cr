require "../spec_helper"
require "../../src/hts/bcf"
require "../../src/hts/bgzf"

class BcfTest
  include TestBcfMultisampleHelper

  @bcf : HTS::Bcf?
  @indexed_bcf : HTS::Bcf?

  def teardown
    @bcf.try &.close
    @indexed_bcf.try &.close
    cleanup_index_files
  end

  private def cleanup_index_files
    index_files = [test_bcf_index_path]

    index_files.each do |file|
      File.delete(file) if File.exists?(file)
    end
  end

  def test_bcf_path
    File.expand_path("../fixtures/test.bcf", __DIR__)
  end

  def test_vcf_path
    File.expand_path("../fixtures/test.vcf", __DIR__)
  end

  def test_bcf_index_path
    File.expand_path("../fixtures/test.bcf.csi.tmp", __DIR__)
  end

  private def with_temp_indexed_vcf_gz(&)
    file = File.tempfile("bcf_tabix_query", ".vcf.gz")
    path = file.path || raise "tempfile path is nil"
    file.close
    begin
      HTS::Bgzf.open(path, "wz") do |bgzf|
        bgzf.puts "##fileformat=VCFv4.3"
        bgzf.puts "##contig=<ID=chr1,length=100>"
        bgzf.puts "#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO"
        bgzf.puts "chr1\t9\t.\tC\tG\t.\tPASS\t."
        bgzf.puts "chr1\t10\t.\tA\tC\t.\tPASS\t."
        bgzf.puts "chr1\t20\t.\tG\tT\t.\tPASS\t."
        bgzf.puts "chr1\t21\t.\tT\tA\t.\tPASS\t."
      end
      HTS::Bcf.build_index(path, min_shift: 0, verbose: false)
      yield path
    ensure
      File.delete(path) if File.exists?(path)
      File.delete("#{path}.tbi") if File.exists?("#{path}.tbi")
    end
  end

  private def with_temp_indexed_three_sample_vcf_gz(&)
    file = File.tempfile("bcf_tabix_subset", ".vcf.gz")
    path = file.path || raise "tempfile path is nil"
    file.close
    begin
      HTS::Bgzf.open(path, "wz") do |bgzf|
        bgzf.puts "##fileformat=VCFv4.3"
        bgzf.puts "##contig=<ID=chr1,length=100>"
        bgzf.puts "##FORMAT=<ID=GT,Number=1,Type=String,Description=\"Genotype\">"
        bgzf.puts "##FORMAT=<ID=GQ,Number=1,Type=Integer,Description=\"Genotype quality\">"
        bgzf.puts "#CHROM\tPOS\tID\tREF\tALT\tQUAL\tFILTER\tINFO\tFORMAT\tA\tB\tC"
        bgzf.puts "chr1\t10\t.\tA\tC\t.\tPASS\t.\tGT:GQ\t0/0:10\t0/1:20\t1/1:30"
      end
      HTS::Bcf.build_index(path, min_shift: 0, verbose: false)
      yield path
    ensure
      File.delete(path) if File.exists?(path)
      File.delete("#{path}.tbi") if File.exists?("#{path}.tbi")
    end
  end

  def test_query_bgzip_vcf_through_tabix_backend
    with_temp_indexed_vcf_gz do |path|
      HTS::Bcf.open(path) do |vcf|
        positions = [] of Int64
        vcf.query("chr1", 9_i64, 20_i64) { |record| positions << record.pos }
        (positions).should eq([9, 19])

        copies = [] of HTS::Bcf::Record
        vcf.query_copy("chr1:10-20") { |record| copies << record }
        (copies.map(&.pos)).should eq([9, 19])
      end
    end
  end

  def test_indexed_vcf_queries_apply_sample_subset_and_order
    with_temp_indexed_three_sample_vcf_gz do |path|
      HTS::Bcf.open(path, subset: ["C", "A"]) do |vcf|
        reused = [] of {Array(String), Array(Int32)}
        copied = [] of {Array(String), Array(Int32)}

        vcf.query("chr1:1-100") { |record| reused << selected_sample_fields(record) }
        vcf.query_copy("chr1:1-100") { |record| copied << selected_sample_fields(record) }

        expected = [{["1/1", "0/0"], [30, 10]}]
        vcf.samples.should eq(["C", "A"])
        reused.should eq(expected)
        copied.should eq(expected)
      end
    end
  end

  def test_indexed_vcf_queries_allow_an_empty_sample_subset
    with_temp_indexed_three_sample_vcf_gz do |path|
      HTS::Bcf.open(path, subset: [] of String) do |vcf|
        reused = [] of Int64
        copied = [] of Int64

        vcf.query("chr1:1-100") do |record|
          assert_empty_sample_fields(record)
          reused << record.pos
        end
        vcf.query_copy("chr1:1-100") do |record|
          assert_empty_sample_fields(record)
          copied << record.pos
        end

        vcf.samples.should eq([] of String)
        reused.should eq([9_i64])
        copied.should eq([9_i64])
      end
    end
  end

  def test_indexed_vcf_queries_accept_samples_alias
    with_temp_indexed_three_sample_vcf_gz do |path|
      HTS::Bcf.open(path, samples: ["C", "A"]) do |vcf|
        results = [] of {Array(String), Array(Int32)}
        vcf.query("chr1:1-100") { |record| results << selected_sample_fields(record) }

        vcf.samples.should eq(["C", "A"])
        results.should eq([{["1/1", "0/0"], [30, 10]}])
      end
    end
  end

  def test_indexed_vcf_queries_subset_with_site_only_unpacking
    with_temp_indexed_three_sample_vcf_gz do |path|
      HTS::Bcf.open(path, subset: ["C", "A"], unpack: :site_only) do |vcf|
        reused = [] of Int64
        copied = [] of Int64

        vcf.query("chr1:1-100") do |record|
          record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
          reused << record.pos
        end
        vcf.query_copy("chr1:1-100") do |record|
          record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
          copied << record.pos
        end

        vcf.samples.should eq(["C", "A"])
        reused.should eq([9_i64])
        copied.should eq([9_i64])
      end
    end
  end

  private def with_temp_three_sample_bcf(&)
    file = File.tempfile("three_sample_subset_test", ".bcf")
    path = file.path || raise "tempfile path is nil"
    begin
      file.close

      header = HTS::Bcf::Header.new
      header.version = "VCFv4.3"
      header.append("##contig=<ID=1,length=100>")
      header.append("##FORMAT=<ID=GT,Number=1,Type=String,Description=\"Genotype\">")
      header.append("##FORMAT=<ID=GQ,Number=1,Type=Integer,Description=\"Genotype quality\">")
      header.add_sample("A", sync: false)
      header.add_sample("B", sync: false)
      header.add_sample("C", sync: true)

      HTS::Bcf.open(path, "wb") do |bcf|
        bcf.write_header(header)

        record = HTS::Bcf::Record.new(header)
        record.rid = HTS::LibHTS2.bcf_hdr_name2id(header, "1")
        record.pos = 9

        rc = HTS::LibHTS.bcf_update_alleles_str(header, record, "A,C")
        raise "bcf_update_alleles_str failed (rc=#{rc})" if rc < 0

        genotypes = [
          HTS::LibHTS2.bcf_gt_unphased(0), HTS::LibHTS2.bcf_gt_unphased(0),
          HTS::LibHTS2.bcf_gt_unphased(0), HTS::LibHTS2.bcf_gt_unphased(1),
          HTS::LibHTS2.bcf_gt_unphased(1), HTS::LibHTS2.bcf_gt_unphased(1),
        ]
        rc = HTS::LibHTS2.bcf_update_genotypes(header, record, genotypes.to_unsafe, genotypes.size)
        raise "bcf_update_genotypes failed (rc=#{rc})" if rc < 0

        gq = [10, 20, 30]
        rc = HTS::LibHTS2.bcf_update_format_int32(header, record, "GQ", gq.to_unsafe, gq.size)
        raise "bcf_update_format_int32 failed for GQ (rc=#{rc})" if rc < 0

        bcf << record
      end

      yield path
    ensure
      File.delete(path) if File.exists?(path)
    end
  end

  private def with_temp_indexed_three_sample_bcf(&)
    with_temp_three_sample_bcf do |path|
      index_path = "#{path}.csi"
      begin
        HTS::Bcf.build_index(path, index_path, 14, 0, false)
        yield path, index_path
      ensure
        File.delete(index_path) if File.exists?(index_path)
      end
    end
  end

  private def selected_sample_fields(record : HTS::Bcf::Record) : {Array(String), Array(Int32)}
    format = record.format
    genotypes = format.get_string("GT") || raise "GT should be present"
    qualities = (format.get_int("GQ") || raise "GQ should be present").map { |value| value || raise "GQ contains a missing value" }
    {genotypes, qualities}
  end

  private def assert_empty_sample_fields(record : HTS::Bcf::Record) : Nil
    record.format.get_string("GT").should eq([] of String)
    record.format.get_int("GQ").should eq([] of Int32?)
  end

  def bcf
    @bcf ||= with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) { HTS::Bcf.new(test_bcf_path) }
  end

  def indexed_bcf : HTS::Bcf
    if indexed_bcf = @indexed_bcf
      indexed_bcf
    else
      HTS::Bcf.build_index(test_bcf_path, test_bcf_index_path, 14, 0, false)
      @indexed_bcf = with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) do
        HTS::Bcf.new(test_bcf_path, "r", test_bcf_index_path)
      end
      if indexed_bcf = @indexed_bcf
        indexed_bcf
      else
        raise "indexed_bcf was not initialized"
      end
    end
  end

  def test_new
    # test.bcf is an older fixture whose MQ header triggers an htslib warning.
    # Keep errors visible while avoiding a warning-only line in normal spec output.
    b = with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) { HTS::Bcf.new(test_bcf_path) }
    (b).should be_a(HTS::Bcf)
    b.close
    (b.closed?).should be_true
  end

  # def test_new_with_block
  #   expect_raises do
  #     HTS::Bcf.new(test_bcf_path) {}
  #   end
  # end

  def test_open
    b = with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) { HTS::Bcf.open(test_bcf_path) }
    (b).should be_a(HTS::Bcf)
    b.close
    (b.closed?).should be_true
  end

  def test_open_with_block
    f = with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) do
      HTS::Bcf.open(test_bcf_path) do |bcf|
        (bcf).should be_a(HTS::Bcf)
      end
    end
    (f.closed?).should be_true
  end

  def test_unpack_levels_are_applied_to_records
    levels = {
      site_only: HTS::LibHTS2::BCF_UN_SHR,
      info:      HTS::LibHTS2::BCF_UN_INFO,
      format:    HTS::LibHTS2::BCF_UN_FMT,
      all:       HTS::LibHTS2::BCF_UN_ALL,
    }

    levels.each do |level, expected|
      HTS::Bcf.open(test_bcf_path, unpack: level) do |file|
        (file.first.to_unsafe.value.max_unpack).should eq(expected)
      end
    end
  end

  def test_unpack_level_is_applied_to_copy_and_indexed_reads
    HTS::Bcf.open(test_bcf_path, unpack: :info) do |file|
      (file.to_a.first.to_unsafe.value.max_unpack).should eq(HTS::LibHTS2::BCF_UN_INFO)
    end

    HTS::Bcf.build_index(test_bcf_path, test_bcf_index_path, 14, 0, false)
    HTS::Bcf.open(test_bcf_path, "r", test_bcf_index_path, unpack: :site_only) do |file|
      file.query("poo:4000-4100") do |record|
        (record.to_unsafe.value.max_unpack).should eq(HTS::LibHTS2::BCF_UN_SHR)
      end
      file.query_copy("poo:4000-4100") do |record|
        (record.to_unsafe.value.max_unpack).should eq(HTS::LibHTS2::BCF_UN_SHR)
      end
    end
  end

  def test_site_only_vcf_read_skips_format_columns
    HTS::Bcf.open(test_vcf_path, unpack: :site_only) do |file|
      record = file.first
      (record.chrom).should eq("poo")
      (record.ref).should eq("T")
      (record.info.get_int("DP")).should eq([31])
      (record.to_unsafe.value.indiv.l).should eq(0)
      (record.format.get_string("GT")).should be_nil
    end

    HTS::Bcf.open(test_vcf_path, unpack: :format) do |file|
      (file.first.format.get_string("GT")).should eq(["1/1"])
    end
  end

  def test_unknown_unpack_level_is_rejected
    expect_raises(ArgumentError, "Unknown BCF unpack level: :unknown") do
      HTS::Bcf.new(test_bcf_path, unpack: :unknown)
    end
  end

  def test_selective_unpacking_is_rejected_for_writing
    file = File.tempfile("selective_unpack_write", ".bcf")
    path = file.path || raise "tempfile path is nil"
    file.close

    expect_raises(ArgumentError, "Selective unpacking is only available when reading BCF/VCF files") do
      HTS::Bcf.new(path, "wb", unpack: :site_only)
    end
  ensure
    File.delete(path) if path && File.exists?(path)
  end

  def test_file_name
    (bcf.file_name).should eq(test_bcf_path)
  end

  def test_header
    (bcf.header).should be_a(HTS::Bcf::Header)
  end

  def test_mode
    (bcf.mode).should eq("r")
  end

  def test_file_format
    (bcf.file_format).should eq("bcf")
  end

  def test_file_format_version
    (bcf.file_format_version).should eq("2.2")
  end

  def test_nsamples
    (bcf.nsamples).should eq(1)
  end

  def test_samples
    (bcf.samples).should eq(["poo.sort.bam"])
  end

  def test_initialize_no_file_bcf
    with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogOff) do
      expect_raises(HTS::Bcf::OpenError) { HTS::Bcf.new("/tmp/no_such_file") }
    end
  end

  def test_initialize_with_subset
    with_temp_multisample_bcf do |path|
      subset_bcf = HTS::Bcf.new(path, subset: ["B"])

      (subset_bcf.samples).should eq(["B"])
      (subset_bcf.nsamples).should eq(1)
      (subset_bcf.first.format.get_string("GT")).should eq(["0/1"])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_open_without_block_accepts_samples_alias
    with_temp_three_sample_bcf do |path|
      reader = HTS::Bcf.open(path, samples: ["C", "A"])

      reader.samples.should eq(["C", "A"])
      selected_sample_fields(reader.first).should eq({["1/1", "0/0"], [30, 10]})
    ensure
      reader.try &.close
    end
  end

  def test_initialize_accepts_empty_samples
    with_temp_three_sample_bcf do |path|
      reader = HTS::Bcf.new(path, samples: [] of String)

      reader.samples.should eq([] of String)
      assert_empty_sample_fields(reader.first)
    ensure
      reader.try &.close
    end
  end

  def test_open_rejects_combining_samples_with_subset
    expect_raises(ArgumentError, /specify either samples: or subset:/) do
      HTS::Bcf.open(test_bcf_path, samples: ["C"], subset: [] of String) { }
    end
  end

  def test_sequential_bcf_allows_an_empty_sample_subset
    with_temp_three_sample_bcf do |path|
      subset_bcf = HTS::Bcf.new(path, subset: [] of String)
      record = subset_bcf.first

      subset_bcf.samples.should eq([] of String)
      subset_bcf.nsamples.should eq(0)
      assert_empty_sample_fields(record)
    ensure
      subset_bcf.try &.close
    end
  end

  def test_subset_records_use_source_header_mapping
    with_temp_three_sample_bcf do |path|
      subset_bcf = HTS::Bcf.new(path, subset: ["C", "A"])
      record = subset_bcf.first

      (subset_bcf.samples).should eq(["C", "A"])
      (subset_bcf.nsamples).should eq(2)
      (record.format.get_string("GT")).should eq(["1/1", "0/0"])
      (record.format.get_int("GQ")).should eq([30, 10])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_subset_records_use_source_header_mapping_with_copy
    with_temp_three_sample_bcf do |path|
      subset_bcf = HTS::Bcf.new(path, subset: ["B", "A"])
      record = subset_bcf.to_a.first

      (subset_bcf.samples).should eq(["B", "A"])
      (record.format.get_string("GT")).should eq(["0/1", "0/0"])
      (record.format.get_int("GQ")).should eq([20, 10])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_indexed_queries_apply_the_same_sample_subset
    with_temp_indexed_three_sample_bcf do |path, index_path|
      subset_bcf = HTS::Bcf.new(path, "r", index_path, subset: ["C", "A"])
      reused = [] of {Array(String), Array(Int32)}
      copied = [] of {Array(String), Array(Int32)}

      subset_bcf.query("1:1-100") do |record|
        reused << selected_sample_fields(record)
      end
      subset_bcf.query_copy("1:1-100") do |record|
        copied << selected_sample_fields(record)
      end

      expected = [{["1/1", "0/0"], [30, 10]}]
      (subset_bcf.samples).should eq(["C", "A"])
      (reused).should eq(expected)
      (copied).should eq(expected)
    ensure
      subset_bcf.try &.close
    end
  end

  def test_indexed_bcf_queries_allow_an_empty_sample_subset
    with_temp_indexed_three_sample_bcf do |path, index_path|
      subset_bcf = HTS::Bcf.new(path, "r", index_path, subset: [] of String)
      reused = [] of Int64
      copied = [] of Int64

      subset_bcf.query("1:1-100") do |record|
        assert_empty_sample_fields(record)
        reused << record.pos
      end
      subset_bcf.query_copy("1:1-100") do |record|
        assert_empty_sample_fields(record)
        copied << record.pos
      end

      subset_bcf.samples.should eq([] of String)
      subset_bcf.nsamples.should eq(0)
      reused.should eq([9_i64])
      copied.should eq([9_i64])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_indexed_bcf_queries_subset_with_site_only_unpacking
    with_temp_indexed_three_sample_bcf do |path, index_path|
      subset_bcf = HTS::Bcf.new(path, "r", index_path, subset: ["C", "A"], unpack: :site_only)
      reused = [] of Int64
      copied = [] of Int64

      subset_bcf.query("1:1-100") do |record|
        record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
        reused << record.pos
      end
      subset_bcf.query_copy("1:1-100") do |record|
        record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
        copied << record.pos
      end

      subset_bcf.samples.should eq(["C", "A"])
      reused.should eq([9_i64])
      copied.should eq([9_i64])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_indexed_bcf_empty_subset_with_site_only_unpacking
    with_temp_indexed_three_sample_bcf do |path, index_path|
      subset_bcf = HTS::Bcf.new(path, "r", index_path, subset: [] of String, unpack: :site_only)
      reused = [] of Int64
      copied = [] of Int64

      subset_bcf.query("1:1-100") do |record|
        record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
        reused << record.pos
      end
      subset_bcf.query_copy("1:1-100") do |record|
        record.to_unsafe.value.max_unpack.should eq(HTS::LibHTS2::BCF_UN_SHR)
        copied << record.pos
      end

      subset_bcf.samples.should eq([] of String)
      subset_bcf.nsamples.should eq(0)
      reused.should eq([9_i64])
      copied.should eq([9_i64])
    ensure
      subset_bcf.try &.close
    end
  end

  def test_index_is_loaded_lazily
    with_temp_indexed_three_sample_bcf do |path, index_path|
      file = HTS::Bcf.new(path, "r", index_path)
      file.index_loaded?.should be_false
      file.query("1:1-100") { |_| }
      file.index_loaded?.should be_true
    ensure
      file.try &.close
    end
  end

  def test_load_index_retains_reloads_and_clears_the_index
    with_temp_indexed_three_sample_bcf do |path, index_path|
      file = HTS::Bcf.new(path)
      begin
        file.load_index(index_path).should be(file)
        file.index_loaded?.should be_true
        file.load_index(index_path).should be(file)
        file.index_loaded?.should be_true

        with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogOff) do
          file.try_load_index("#{index_path}.missing").should be_false
          expect_raises(HTS::Bcf::MissingIndexError) { file.load_index("#{index_path}.missing") }
        end
        file.index_loaded?.should be_false
      ensure
        file.close
      end
      file.closed?.should be_true
    end
  end

  def test_class_build_index_uses_default_index_name
    with_temp_three_sample_bcf do |path|
      index_path = "#{path}.csi"
      begin
        HTS::Bcf.build_index(path, verbose: false)
        File.exists?(index_path).should be_true
      ensure
        File.delete(index_path) if File.exists?(index_path)
      end
    end
  end

  def test_instance_build_index_uses_default_index_name
    with_temp_three_sample_bcf do |path|
      index_path = "#{path}.csi"
      begin
        HTS::Bcf.open(path) do |file|
          file.build_index(verbose: false).should be(file)
        end
        File.exists?(index_path).should be_true
      ensure
        File.delete(index_path) if File.exists?(index_path)
      end
    end
  end

  def test_write_build_index_for_header_only_bcf
    file = File.tempfile("bcf_auto_index", ".bcf")
    path = file.path || raise "tempfile path is nil"
    file.close
    index_path = "#{path}.csi"

    header = HTS::Bcf::Header.new
    header.version = "VCFv4.3"
    header.append("##contig=<ID=1,length=100>")
    header.add_sample("sample", sync: true)

    stderr = capture_stderr do
      HTS::Bcf.open(path, "wb", build_index: true) do |bcf|
        bcf.write_header(header)
      end
    end
    stderr.should contain("Create index")
    File.exists?(index_path).should be_true
  ensure
    File.delete(path) if path && File.exists?(path)
    File.delete(index_path) if index_path && File.exists?(index_path)
  end

  private def index_test_header
    header = HTS::Bcf::Header.new
    header.version = "VCFv4.3"
    header.append("##contig=<ID=chr1,length=100000>")
    header.sync
    header
  end

  private def record_for_index(header : HTS::Bcf::Header, pos : Int64, rid = 0)
    record = HTS::Bcf::Record.new(header)
    record.rid = rid
    record.pos = pos
    HTS::LibHTS.bcf_update_alleles_str(header, record, "A,C").should eq(0)
    record
  end

  def test_write_build_index_with_custom_name
    file = File.tempfile("bcf_auto_index_custom", ".bcf")
    path = file.path
    index_path = "#{path}.custom.csi"
    file.close
    header = index_test_header

    capture_stderr do
      HTS::Bcf.open(path, "wb", index: index_path, threads: 2, build_index: true) do |bcf|
        bcf.write_header(header)
        bcf.write(record_for_index(header, 100_i64))
        bcf.write(record_for_index(header, 300_i64))
      end
    end

    File.exists?("#{path}.csi").should be_false
    HTS::Bcf.open(path, index: index_path) do |bcf|
      positions = [] of Int64
      bcf.query("chr1:250-350") { |record| positions << record.pos }
      positions.should eq([300_i64])
    end
  ensure
    File.delete(path) if path && File.exists?(path)
    File.delete(index_path) if index_path && File.exists?(index_path)
  end

  def test_unsorted_write_does_not_save_index
    file = File.tempfile("bcf_auto_index_unsorted", ".bcf")
    path = file.path
    index_path = "#{path}.csi"
    file.close
    header = index_test_header

    with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogOff) do
      [0, 2].each do |threads|
        HTS::Bcf.open(path, "wb", threads: threads, build_index: true) do |bcf|
          bcf.write_header(header)
          bcf.write(record_for_index(header, 300_i64))
          if threads == 0
            expect_raises(HTS::Bcf::WriteError) { bcf.write(record_for_index(header, 100_i64)) }
          else
            bcf.write(record_for_index(header, 100_i64))
            expect_raises(HTS::Bcf::IndexError) { bcf.close }
            bcf.closed?.should be_true
          end
        end
        File.exists?(index_path).should be_false
      end
    end
  ensure
    File.delete(path) if path && File.exists?(path)
    File.delete(index_path) if index_path && File.exists?(index_path)
  end

  def test_write_build_index_for_bgzip_vcf
    file = File.tempfile("vcf_auto_index", ".vcf.gz")
    path = file.path
    index_path = "#{path}.csi"
    file.close
    header = index_test_header
    header.append("##INFO=<ID=END,Number=1,Type=Integer,Description=\"End position\">")
    header.sync

    capture_stderr do
      HTS::Bcf.open(path, "wz", threads: 2, build_index: true) do |bcf|
        bcf.write_header(header)
        record = record_for_index(header, 49_999_i64)
        record.info.update_int("END", 50_000)
        record.pos = 100_i64
        bcf.write(record)
      end
    end

    HTS::Bcf.open(path) do |bcf|
      positions = [] of Int64
      bcf.query("chr1:40000-45000") { |record| positions << record.pos }
      positions.should eq([100_i64])
    end
  ensure
    File.delete(path) if path && File.exists?(path)
    File.delete(index_path) if index_path && File.exists?(index_path)
  end

  def test_bgzip_vcf_index_rejects_revisited_contig
    file = File.tempfile("vcf_auto_index_unsorted", ".vcf.gz")
    path = file.path
    index_path = "#{path}.csi"
    file.close
    header = index_test_header
    header.append("##contig=<ID=chr2,length=100000>")
    header.sync

    HTS::Bcf.open(path, "wz", build_index: true) do |vcf|
      vcf.write_header(header)
      vcf.write(record_for_index(header, 100_i64, rid: 1))
      vcf.write(record_for_index(header, 100_i64, rid: 0))
      expect_raises(HTS::Bcf::WriteError) { vcf.write(record_for_index(header, 300_i64, rid: 1)) }
    end
    File.exists?(index_path).should be_false
  ensure
    File.delete(path) if path && File.exists?(path)
    File.delete(index_path) if index_path && File.exists?(index_path)
  end

  def test_query_requires_index
    ex = expect_raises(HTS::Bcf::MissingIndexError) do
      bcf.query("poo:4000-4100") { |_| }
    end
    (ex.message.to_s).should contain(test_bcf_path)
    (ex.message.to_s).should contain("Query requires an index")
  end

  def test_query_region
    positions = [] of Int64
    indexed_bcf.query("poo:4000-4500") do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_region_copy
    positions = [] of Int64
    indexed_bcf.query_copy("poo:4000-4500") do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_tid_numeric
    positions = [] of Int64
    tid = indexed_bcf.header.get_tid("poo")
    indexed_bcf.query(tid, 3999_i64, 4500_i64) do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_tid_rejects_header_upper_bound
    tid = indexed_bcf.header.target_count
    expect_raises(ArgumentError, "tid (#{tid}) must be within 0...#{tid}") do
      indexed_bcf.query(tid, 0_i64, 1_i64) { |_| }
    end
    expect_raises(ArgumentError, "tid (#{tid}) must be within 0...#{tid}") do
      indexed_bcf.query_copy(tid, 0_i64, 1_i64) { |_| }
    end
  end

  def test_query_chrom_numeric
    positions = [] of Int64
    indexed_bcf.query("poo", 4000_i64, 4500_i64) do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_multi_regions
    positions = [] of Int64
    indexed_bcf.query(["poo:4000-4100", "poo:4300-4400"]) do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_multi_regions_copy
    positions = [] of Int64
    indexed_bcf.query_copy(["poo:4000-4100", "poo:4300-4400"]) do |record|
      positions << record.pos
    end
    (positions).should eq([4020, 4309, 4336])
  end

  def test_query_invalid_region_message
    ex = expect_raises(HTS::Bcf::QueryError) do
      indexed_bcf.query("unknown:1-10") { |_| }
    end
    (ex.message.to_s).should contain("unknown:1-10")
    (ex.message.to_s).should contain(test_bcf_path)
  end

  def test_query_invalid_chrom_message
    ex = expect_raises(ArgumentError) do
      indexed_bcf.query("unknown", 1_i64, 10_i64) { |_| }
    end
    (ex.message.to_s).should contain("Unknown reference name")
    (ex.message.to_s).should contain(test_bcf_path)
  end

  def test_each
    bcf.each do |record|
      (record).should be_a(HTS::Bcf::Record)
    end
  end

  def test_each_copy
    bcf.each_copy do |record|
      (record).should be_a(HTS::Bcf::Record)
    end
  end

  def test_collection_helpers_keep_independent_records
    HTS::Bcf.open(test_bcf_path) do |file|
      records = file.map { |record| record }
      (records.size > 1).should be_true
      expected_positions = records.map(&.pos)
      expected_positions.uniq.size.should be > 1
      records.map(&.pos).should eq(expected_positions)
      records[0].should_not be(records[1])

      file.rewind
      first_two = file.first(2)
      first_two.map(&.pos).should eq(expected_positions.first(2))
      first_two[0].should_not be(first_two[1])
      file.first?.try(&.pos).should eq(expected_positions[2])

      file.rewind
      file.first.pos.should eq(expected_positions[0])
      file.rewind
      file.first(0).should be_empty
      expect_raises(ArgumentError) { file.first(-1) }
    end
  end

  def test_collection_helpers_at_eof
    HTS::Bcf.open(test_bcf_path) do |file|
      (file.to_a.size > 0).should be_true
      file.first?.should be_nil
      file.first(2).should be_empty
      file.map(&.pos).should be_empty
      expect_raises(Enumerable::EmptyError) { file.first }
    end
  end

  def test_stream_predicates_index_and_sum
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.map(&.pos)
      first_pos = positions.first

      file.rewind
      file.count { |record| record.pos == first_pos }.should eq(positions.count(first_pos))
      file.rewind
      file.any? { |record| record.pos == first_pos }.should be_true
      file.rewind
      file.all? { |record| record.pos >= 0 }.should be_true
      file.rewind
      file.none? { |record| record.pos < 0 }.should be_true

      file.rewind
      indexed = [] of {Int32, Int64}
      file.each_with_index do |record, index|
        indexed << {index, record.pos}
      end.should be(file)
      indexed.map(&.[0]).should eq((0...positions.size).to_a)
      indexed.map(&.[1]).should eq(positions)

      file.rewind
      file.sum(&.pos).should eq(positions.sum)
      file.rewind
      file.sum(7_i64, &.pos).should eq(positions.sum + 7)
    end
  end

  def test_one_and_index_scan_from_current_position
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.pos
      target = positions[1]
      file.rewind

      seen = 0
      file.one? do |_record|
        seen += 1
        seen == 1
      end.should be_true
      file.one? { |_| true }.should be_false

      file.rewind
      file.one? { |_| true }.should be_false
      file.rewind
      file.index { |record| record.pos == target }.should eq(positions.index(target))
      file.rewind
      file.index! { |record| record.pos == target }.should eq(positions.index(target))
      file.index { |_| false }.should be_nil
      expect_raises(Enumerable::NotFoundError) { file.index! { |_| false } }
    end
  end

  def test_each_copy_with_index_keeps_records_independent
    HTS::Bcf.open(test_bcf_path) do |file|
      indexed = [] of {Int32, HTS::Bcf::Record}
      file.each_copy_with_index do |record, index|
        indexed << {index, record}
      end.should be(file)

      (indexed.size > 1).should be_true
      indexed.map(&.[0]).should eq((0...indexed.size).to_a)
      indexed[0][1].should_not be(indexed[1][1])
      (indexed.map { |_, record| record.pos }.uniq!.size > 1).should be_true
    end
  end

  def test_find_returns_an_independent_record
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.map(&.pos)
      target = positions[1]

      file.rewind
      matched = nil.as(HTS::Bcf::Record?)
      found = file.find do |record|
        matched = record if record.pos == target
        record.pos == target
      end
      found.should be(matched)
      found.try(&.pos).should eq(target)
      file.to_a.size.should be > 0
      found.try(&.pos).should eq(target)

      file.rewind
      file.find! { |record| record.pos == target }.pos.should eq(target)
      file.find(:missing) { |_| false }.should eq(:missing)
      file.find { |_| false }.should be_nil
      file.rewind
      expect_raises(Enumerable::NotFoundError) { file.find! { |_| false } }
    end
  end

  def test_map_with_index_keeps_returned_records_independent
    HTS::Bcf.open(test_bcf_path) do |file|
      indexed = file.map_with_index { |record, index| {index, record} }
      (indexed.size > 1).should be_true
      indexed.map(&.[0]).should eq((0...indexed.size).to_a)
      indexed[0][1].should_not be(indexed[1][1])
      (indexed.map { |_, record| record.pos }.uniq!.size > 1).should be_true
    end
  end

  def test_select_returns_stable_matching_records
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.pos
      cutoff = positions[1]
      file.rewind
      selected = file.select { |record| record.pos >= cutoff }
      selected.map(&.pos).should eq(positions.select { |pos| pos >= cutoff })
      selected[0].should_not be(selected[1])

      file.rewind
      file.to_a.size.should eq(positions.size)
      selected.map(&.pos).should eq(positions.select { |pos| pos >= cutoff })
      file.select { |_| true }.should be_empty
    end
  end

  def test_reject_returns_stable_records
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.pos
      cutoff = positions[1]
      file.rewind
      rejected = file.reject { |record| record.pos < cutoff }
      rejected.map(&.pos).should eq(positions.reject { |pos| pos < cutoff })
      rejected[0].should_not be(rejected[1])

      file.rewind
      file.to_a.size.should eq(positions.size)
      rejected.map(&.pos).should eq(positions.reject { |pos| pos < cutoff })
      file.reject { |_| false }.should be_empty
    end
  end

  def test_partition_returns_two_stable_record_groups
    HTS::Bcf.open(test_bcf_path) do |file|
      positions = file.pos
      cutoff = positions[1]
      file.rewind
      matching, other = file.partition { |record| record.pos < cutoff }
      expected_matching, expected_other = positions.partition { |pos| pos < cutoff }
      matching.map(&.pos).should eq(expected_matching)
      other.map(&.pos).should eq(expected_other)

      file.rewind
      file.to_a.size.should eq(positions.size)
      matching.map(&.pos).should eq(expected_matching)
      other.map(&.pos).should eq(expected_other)
      file.partition { |_| true }.should eq({[] of HTS::Bcf::Record, [] of HTS::Bcf::Record})
    end
  end

  def test_max_by_returns_a_stable_record
    HTS::Bcf.open(test_bcf_path) do |file|
      expected_pos = file.pos.max
      file.rewind
      selected = file.max_by(&.pos)
      selected.pos.should eq(expected_pos)

      file.rewind
      file.max_by?(&.pos).try(&.pos).should eq(expected_pos)
      selected.pos.should eq(expected_pos)
      file.max_by?(&.pos).should be_nil
      expect_raises(Enumerable::EmptyError) { file.max_by(&.pos) }
    end
  end

  def test_min_by_returns_a_stable_record
    HTS::Bcf.open(test_bcf_path) do |file|
      expected_pos = file.pos.min
      file.rewind
      selected = file.min_by(&.pos)
      selected.pos.should eq(expected_pos)

      file.rewind
      file.min_by?(&.pos).try(&.pos).should eq(expected_pos)
      selected.pos.should eq(expected_pos)
      file.min_by?(&.pos).should be_nil
      expect_raises(Enumerable::EmptyError) { file.min_by(&.pos) }
    end
  end

  def test_minmax_by_returns_stable_records
    HTS::Bcf.open(test_bcf_path) do |file|
      expected_min, expected_max = file.pos.minmax
      file.rewind
      minimum, maximum = file.minmax_by(&.pos)
      minimum.pos.should eq(expected_min)
      maximum.pos.should eq(expected_max)

      file.rewind
      optional_min, optional_max = file.minmax_by?(&.pos)
      optional_min.try(&.pos).should eq(expected_min)
      optional_max.try(&.pos).should eq(expected_max)
      minimum.pos.should eq(expected_min)
      maximum.pos.should eq(expected_max)
      file.minmax_by?(&.pos).should eq({nil, nil})
      expect_raises(Enumerable::EmptyError) { file.minmax_by(&.pos) }
    end
  end

  def test_chrom
    act = bcf.chrom
    exp = bcf.map(&.chrom)
    (act).should eq(exp)
  end

  def test_pos
    act = bcf.pos
    exp = bcf.map(&.pos)
    (act).should eq(exp)
  end

  def test_endpos
    act = bcf.endpos
    exp = bcf.map(&.endpos)
    (act).should eq(exp)
  end

  def test_id
    act = bcf.id
    exp = bcf.map(&.id)
    (act).should eq(exp)
  end

  def test_ref
    act = bcf.ref
    exp = bcf.map(&.ref)
    (act).should eq(exp)
  end

  def test_alt
    act = bcf.alt
    exp = bcf.map(&.alt)
    (act).should eq(exp)
  end

  def test_qual
    act = bcf.qual
    exp = bcf.map(&.qual)
    (act).should eq(exp)
  end

  def test_filter
    act = bcf.filter
    exp = bcf.map(&.filter)
    (act).should eq(exp)
  end
end

describe BcfTest do
  {% for method in BcfTest.methods.select(&.name.stringify.starts_with?("test_")) %}
    it {{ method.name.stringify[5..].gsub(/_/, " ") }} do
      spec_case = BcfTest.new
      begin
        spec_case.{{ method.name.id }}
      ensure
        spec_case.teardown
      end
    end
  {% end %}
end
