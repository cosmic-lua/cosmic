--- The cases that cosmic and Python read in two ways, by why. `run.tl` reads it.
local record Differs
  --- With every Python.
  always: {string: {string}}
  --- With some versions of Python or of its expat.
  sometimes: {string: {string}}
end

local DIFFERS: Differs = {
  always = {
    ["an entry of a kind that is not known gives its bytes here, and Python passes over them"] = {
      "tar-test_compat_solaris_tar_acl.tar",
    },
    ["a directory with a body is refused"] = {
      "tar-test_compat_tar_directory_1.tar",
    },
    ["a sparse file is `other` here, with the bytes that the archive stores"] = {
      "tar-test_read_format_gtar_sparse_1_13.tar",
      "tar-test_read_format_gtar_sparse_reuse.tar",
      "tar-test_read_format_gtar_sparse_1_17.tar",
      "tar-test_read_format_gtar_sparse_1_17_posix00.tar",
      "tar-test_read_format_gtar_sparse_1_17_posix01.tar",
      "tar-test_read_format_gtar_sparse_1_17_posix10.tar",
      "tar-test_read_format_gtar_sparse_1_17_posix10_modified.tar",
      "tar-test_read_format_tar_gnu_sparse_map_invalid.tar",
      "tar-test_read_format_tar_gnu_sparse_map_overflow.tar",
      "tar-test_read_format_tar_sparse_remainder.tar",
    },
    ["a malformed pax record is refused, where Python stops as at the end"] = {
      "tar-test_read_format_tar_acl_oob_read.tar",
    },
    ["a path in a pax global header is refused"] = {
      "tar-test_read_format_tar_pax_global_header.tar",
    },
    ["a pax time that no integer holds is passed over, where Python takes 0"] = {
      "tar-test_read_format_tar_pax_timestamps.tar",
    },
    ["an entity that only a DTD declares is refused, where expat passes over it"] = {
      "xml-eduni_errata-2e_E19.xml",
      "xml-ibm_not-wf_p28a_ibm28an01.xml",
      "xml-ibm_valid_P09_ibm09v03.xml",
      "xml-ibm_valid_P09_ibm09v05.xml",
      "xml-ibm_valid_P28_ibm28v02.xml",
      "xml-ibm_valid_P32_ibm32v02.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n01.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n07.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n08.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n09.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n13.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n15.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n19.xml",
      "xml-ibm_xml-1.1_not-wf_P77_ibm77n20.xml",
      "xml-japanese_pr-xml-little-endian.xml",
      "xml-japanese_pr-xml-utf-16.xml",
      "xml-japanese_pr-xml-utf-8.xml",
      "xml-sun_valid_not-sa02.xml",
      "xml-sun_valid_not-sa03.xml",
      "xml-sun_valid_not-sa04.xml",
      "xml-sun_valid_pe00.xml",
      "xml-xmltest_valid_not-sa_031.xml",
    },
    ["names follow the fifth edition of XML 1.0, and expat the fourth"] = {
      "xml-eduni_errata-4e_014.xml",
      "xml-eduni_errata-4e_016.xml",
      "xml-eduni_errata-4e_019.xml",
      "xml-eduni_errata-4e_ibm04av01.xml",
      "xml-eduni_errata-4e_ibm04v01.xml",
      "xml-eduni_errata-4e_ibm05v01.xml",
      "xml-eduni_errata-4e_ibm05v02.xml",
      "xml-eduni_errata-4e_ibm05v03.xml",
      "xml-eduni_errata-4e_ibm89n06.xml",
      "xml-eduni_errata-4e_ibm89n07.xml",
      "xml-eduni_errata-4e_ibm89n08.xml",
      "xml-eduni_errata-4e_ibm89n09.xml",
      "xml-eduni_errata-4e_ibm89n10.xml",
      "xml-eduni_errata-4e_ibm89n11.xml",
      "xml-eduni_errata-4e_ibm89n12.xml",
      "xml-eduni_xml-1.1_015.xml",
      "xml-eduni_xml-1.1_016.xml",
      "xml-eduni_xml-1.1_017.xml",
      "xml-eduni_xml-1.1_018.xml",
      "xml-eduni_xml-1.1_019.xml",
      "xml-eduni_xml-1.1_out_015.xml",
      "xml-eduni_xml-1.1_out_017.xml",
      "xml-eduni_xml-1.1_out_018.xml",
      "xml-ibm_xml-1.1_valid_P04_ibm04v01.xml",
      "xml-ibm_xml-1.1_valid_P04a_ibm04av01.xml",
      "xml-ibm_xml-1.1_valid_P05_ibm05v01.xml",
      "xml-ibm_xml-1.1_valid_P05_ibm05v02.xml",
      "xml-ibm_xml-1.1_valid_P05_ibm05v03.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v02.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v03.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v08.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v09.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v14.xml",
      "xml-ibm_xml-1.1_valid_P77_ibm77v15.xml",
    },
    ["a byte order mark beside another encoding's name is refused"] = {
      "xml-eduni_misc_007.xml",
    },
    ["a second name in an extra field is passed over, where Python refuses the entry"] = {
      "zip-test_read_format_zip_7075_utf8_paths.zip",
    },
    ["bzip2 and LZMA are not read"] = {
      "zip-test_read_format_zip_7z_lzma.zip",
      "zip-test_read_format_zip_bzip2.zipx",
      "zip-test_read_format_zip_bzip2_multi.zipx",
      "zip-test_read_format_zip_lzma.zipx",
      "zip-test_read_format_zip_lzma_alone_large_size.zip",
      "zip-test_read_format_zip_lzma_multi.zipx",
      "zip-test_read_format_zip_lzma_stream_end.zipx",
    },
    ["bytes between the directory and its end record are refused"] = {
      "zip-test_read_format_zip_padded1.zip",
      "zip-test_read_format_zip_padded3.zip",
    },
    ["a size that is wrong by 4 GiB is refused"] = {
      "zip-test_read_format_zip_uncompressed_size_off_by_4gib.zip",
    },
  },
  sometimes = {
    ["zstd is read here, and by Python from 3.14 on"] = {
      "zip-test_read_format_zip_zstd.zipx",
      "zip-test_read_format_zip_zstd_full_buffer.zip",
      "zip-test_read_format_zip_zstd_multi.zipx",
    },
    ["an XML declaration of version 2.0 is refused, and older expats read it"] = { "xml-eduni_xml-1.1_008.xml" },
  },
}

return DIFFERS
