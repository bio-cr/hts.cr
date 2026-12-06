require "../spec_helper"

lib HTSSpecStdio
  fun fopen(filename : LibC::Char*, mode : LibC::Char*) : HTS::LibHTS::StdioFile*
  fun fclose(file : HTS::LibHTS::StdioFile*) : LibC::Int
end

private def make_region_list(regions : Array(String), data : Void*, getid : HTS::LibHTS::HtsName2idF)
  names = regions.map(&.to_unsafe)
  count = 0
  list = HTS::LibHTS.hts_reglist_create(names.to_unsafe, names.size, pointerof(count), data, getid)
  raise "Failed to create region list" if list.null?
  {list, count.to_u32}
end

describe "Versioned HTSlib bindings" do
  HTS::LibHTS2.htslib_at_least(1, 24) do
    it "reads lines from both FILE and hFILE" do
      file = File.tempfile("htslib_getline")
      path = file.path
      file << "alpha\r\nbeta\n"
      file.close

      stdio = HTSSpecStdio.fopen(path, "rb")
      hfile = HTS::LibHTS.hopen(path, "r")
      stdio.null?.should be_false
      hfile.null?.should be_false

      line = HTS::LibHTS::KstringT.new
      begin
        ["alpha", "beta"].each do |expected|
          line.l = 0
          HTS::LibHTS.kfgetline(pointerof(line), stdio).should eq(0)
          String.new(line.s, line.l.to_i).should eq(expected)

          line.l = 0
          HTS::LibHTS.khgetline(pointerof(line), hfile).should eq(0)
          String.new(line.s, line.l.to_i).should eq(expected)
        end
        HTS::LibHTS.kfgetline(pointerof(line), stdio).should eq(-1)
        HTS::LibHTS.khgetline(pointerof(line), hfile).should eq(-1)
      ensure
        HTS::LibHTS.hts_free(line.s.as(Void*)) unless line.s.null?
      end
    ensure
      HTSSpecStdio.fclose(stdio) if stdio && !stdio.null?
      HTS::LibHTS.hclose(hfile) if hfile && !hfile.null?
      file.try &.close
      File.delete(path) if path && File.exists?(path)
    end
  end

  HTS::LibHTS2.htslib_at_least(1, 25) do
    it "queries a BCF file with a native region list" do
      path = File.expand_path("../fixtures/test.bcf", __DIR__)
      index = File.tempfile("htslib_bcf_regions", ".csi")
      index_path = index.path
      index.close
      with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) do
        HTS::Bcf.build_index(path, index_path, verbose: false)
      end
      idx = HTS::LibHTS.bcf_index_load2(path, index_path)
      idx.null?.should be_false

      with_htslib_log_level(HTS::LibHTS::HtsLogLevel::HtsLogError) do
        HTS::Bcf.open(path) do |bcf|
          getid = ->(hdr : Void*, name : LibC::Char*) {
            HTS::LibHTS2.bcf_hdr_name2id(hdr.as(HTS::LibHTS::BcfHdrT*), name)
          }
          list, count = make_region_list(["poo:4000-4100", "poo:4021-4050", "poo:4300-4400"], bcf.header.to_unsafe.as(Void*), getid)
          iter = HTS::LibHTS.bcf_itr_regions(idx, bcf.header, list, count)
          iter.null?.should be_false

          record = HTS::LibHTS.bcf_init
          record.null?.should be_false
          positions = [] of Int64
          while (rc = HTS::LibHTS2.bcf_itr_next(bcf.to_unsafe, iter, record)) >= 0
            positions << record.value.pos
          end
          rc.should eq(-1)
          positions.should eq([4020_i64, 4309_i64, 4336_i64])
        ensure
          HTS::LibHTS.bcf_destroy(record) if record && !record.null?
          HTS::LibHTS.hts_itr_destroy(iter) if iter && !iter.null?
        end
      end
    ensure
      HTS::LibHTS.hts_idx_destroy(idx) if idx && !idx.null?
      index.try &.close
      File.delete(index_path) if index_path && File.exists?(index_path)
    end

    it "queries a Tabix file with a native region list" do
      file = File.tempfile("htslib_tbx_regions", ".bed.gz")
      path = file.path
      index_path = "#{path}.tbi"
      file.close
      HTS::Bgzf.open(path, "wz") do |bgzf|
        bgzf.puts "chr1\t0\t100\twide"
        bgzf.puts "chr1\t200\t300\tfar"
      end
      HTS::Tabix.build_index(path, verbose: false, preset: :bed)
      tbx = HTS::LibHTS.tbx_index_load(path)
      tbx.null?.should be_false
      input = HTS::LibHTS.hts_open(path, "r")
      input.null?.should be_false

      getid = ->(index : Void*, name : LibC::Char*) {
        HTS::LibHTS.tbx_name2id(index.as(HTS::LibHTS::TbxT*), name)
      }
      list, count = make_region_list(["chr1:5-10", "chr1:20-25", "chr1:250-260"], tbx.as(Void*), getid)
      iter = HTS::LibHTS.tbx_itr_regions(tbx, list, count)
      iter.null?.should be_false

      line = HTS::LibHTS::KstringT.new
      begin
        rows = [] of String
        while (rc = HTS::LibHTS2.tbx_itr_next(input, tbx, iter, pointerof(line).as(Void*))) >= 0
          rows << String.new(line.s, line.l.to_i)
        end
        rc.should eq(-1)
        rows.should eq(["chr1\t0\t100\twide", "chr1\t200\t300\tfar"])
      ensure
        HTS::LibHTS.hts_free(line.s.as(Void*)) unless line.s.null?
      end
    ensure
      HTS::LibHTS.hts_itr_destroy(iter) if iter && !iter.null?
      HTS::LibHTS.hts_close(input) if input && !input.null?
      HTS::LibHTS.tbx_destroy(tbx) if tbx && !tbx.null?
      file.try &.close
      File.delete(path) if path && File.exists?(path)
      File.delete(index_path) if index_path && File.exists?(index_path)
    end

    it "removes a tag from every SAM header line of the requested type" do
      header = HTS::Bam::Header.parse("@SQ\tSN:one\tLN:100\tUR:one.fa\n@SQ\tSN:two\tLN:100\tUR:two.fa\n@RG\tID:rg\tUR:keep\n")
      HTS::LibHTS.sam_hdr_remove_tag_all(header, "SQ", "UR").should eq(2)
      HTS::LibHTS.sam_hdr_remove_tag_all(header, "SQ", "UR").should eq(0)
      header.find_tag("SQ", "SN", "one", "UR").should be_nil
      header.find_tag("SQ", "SN", "two", "UR").should be_nil
      header.find_tag("RG", "ID", "rg", "UR").should eq("keep")
    end

    it "strips UR tags when writing CRAM with CramOptRmUr" do
      file = File.tempfile("htslib_cram_rm_ur", ".cram")
      path = file.path
      file.close
      header = HTS::Bam::Header.parse("@HD\tVN:1.6\n@SQ\tSN:ref\tLN:100\tUR:reference.fa\n")

      HTS::Bam.open(path, "wc") do |bam|
        HTS::LibHTS.hts_set_opt(bam, HTS::LibHTS::HtsFmtOption::CramOptNoRef, 1).should eq(0)
        HTS::LibHTS.hts_set_opt(bam, HTS::LibHTS::HtsFmtOption::CramOptRmUr, 1).should eq(0)
        bam.write_header(header)
      end
      HTS::Bam.open(path) do |bam|
        bam.header.target_names.should eq(["ref"])
        bam.header.find_tag("SQ", "SN", "ref", "UR").should be_nil
      end
    ensure
      file.try &.close
      File.delete(path) if path && File.exists?(path)
    end
  end
end
