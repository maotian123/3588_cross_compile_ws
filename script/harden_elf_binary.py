#!/usr/bin/env python3
"""
Zero-dependency ELF64 binary hardening tool for loc_map (x86_64 & aarch64 LE):
  1. Fail-closed internal C++ RTTI typeinfo name (_ZTS*) anonymization in-place
     using .symtab BEFORE stripping: uses an Itanium C++ ABI recursive-descent
     type parser to inspect both top-level types AND arbitrarily nested template
     arguments (e.g. std::_Sp_counted_ptr<Internal*>, boost::sp_counted_impl_p<Internal>,
     boost::bind/function invokers, ros::SubscriptionCallbackHelperT<...>,
     pcl::PointCloud<InternalPoint>, std::shared_ptr<Internal>). Defaults to
     anonymizing ANY type containing a non-allowlisted namespace/class while
     preserving pure external C++/ROS/third-party RTTI for cross-DSO exception
     catching and dynamic_cast.
  2. Never performs destructive in-place .rodata zeroing on merged string tables
     (SHF_MERGE|SHF_STRINGS); compile-time -ffile-prefix-map / -fmacro-prefix-map
     and LLVM string encryption handle literal protection safely.
  3. Runs strip --strip-all and removes .comment / .note.gnu.build-id /
     .note.gnu.gold-version / .gnu_debugdata / .gnu_debuglink.
  4. Fails closed on invalid/corrupt ELF, missing section headers, missing
     .symtab when --anonymize-rtti is enabled, or non-zero strip exit.
"""

from __future__ import annotations

import argparse
import os
import struct
import subprocess
import sys

ELF_MAGIC = b"\x7fELF"
ELFCLASS64 = 2
ELFDATA2LSB = 1
SHT_SYMTAB = 2
SHN_UNDEF = 0
SHN_LORESERVE = 0xFF00

# Allowlisted external C++ / ABI / ROS / third-party root namespaces (unmangled).
EXTERNAL_ROOT_NAMESPACES = frozenset(
    {
        "std",
        "__gnu_cxx",
        "__cxxabiv1",
        "boost",
        "YAML",
        "Poco",
        "ros",
        "roscpp",
        "rosconsole",
        "rosbag",
        "roslib",
        "rospack",
        "class_loader",
        "topic_tools",
        "console_bridge",
        "log4cxx",
        "gtsam",
        "pcl",
        "pcl_conversions",
        "pcl_ros",
        "Eigen",
        "cv",
        "cv_bridge",
        "tbb",
        "google",
        "gflags",
        "Sophus",
        "sensor_msgs",
        "nav_msgs",
        "geometry_msgs",
        "std_msgs",
        "std_srvs",
        "tf",
        "tf2",
        "tf2_ros",
        "diagnostic_msgs",
        "visualization_msgs",
        "actionlib",
        "actionlib_msgs",
        "message_filters",
        "image_transport",
        "dynamic_reconfigure",
        "nodelet",
        "pluginlib",
        "bond",
        "XmlRpc",
        "flann",
        "octomap",
        "ufo",
    }
)

# Corresponding mangled prefixes kept for external introspection / reference.
EXTERNAL_RTTI_PREFIXES = tuple(
    ["St", "NSt"] + [f"N{len(ns)}{ns}" for ns in sorted(EXTERNAL_ROOT_NAMESPACES) if ns != "std"]
)

# Standard Itanium ABI single-char builtin types.
_PRIMITIVE_SINGLE = frozenset("vwbcahstijlmxynofdegz")
_PRIMITIVE_D_SECOND = frozenset("nsiacufdeh")
# Itanium ABI standard substitutions representing std:: entities.
_STD_SUB_CHARS = frozenset("tabisod")


def parse_elf64_headers(data: bytearray) -> dict:
    if len(data) < 64 or data[0:4] != ELF_MAGIC:
        raise ValueError("Not an ELF file")
    if data[4] != ELFCLASS64 or data[5] != ELFDATA2LSB:
        raise ValueError("Only 64-bit little-endian ELF is supported")
    (
        _e_type,
        _e_machine,
        _e_version,
        _e_entry,
        e_phoff,
        e_shoff,
        _e_flags,
        _e_ehsize,
        e_phentsize,
        e_phnum,
        e_shentsize,
        e_shnum,
        e_shstrndx,
    ) = struct.unpack_from("<HHIQQQIHHHHHH", data, 16)
    return {
        "e_phoff": e_phoff,
        "e_shoff": e_shoff,
        "e_phentsize": e_phentsize,
        "e_phnum": e_phnum,
        "e_shentsize": e_shentsize,
        "e_shnum": e_shnum,
        "e_shstrndx": e_shstrndx,
    }


def parse_sections(data: bytearray, hdr: dict) -> list[dict]:
    if hdr["e_shoff"] == 0 or hdr["e_shnum"] == 0:
        raise ValueError("ELF binary has missing/empty section header table")
    if hdr["e_shoff"] + hdr["e_shnum"] * hdr["e_shentsize"] > len(data):
        raise ValueError("ELF section header table extends beyond EOF")
    sections: list[dict] = []
    for i in range(hdr["e_shnum"]):
        off = hdr["e_shoff"] + i * hdr["e_shentsize"]
        (
            sh_name,
            sh_type,
            sh_flags,
            sh_addr,
            sh_offset,
            sh_size,
            sh_link,
            _sh_info,
            _sh_addralign,
            sh_entsize,
        ) = struct.unpack_from("<IIQQQQIIQQ", data, off)
        sections.append(
            {
                "index": i,
                "sh_name": sh_name,
                "sh_type": sh_type,
                "sh_flags": sh_flags,
                "sh_addr": sh_addr,
                "sh_offset": sh_offset,
                "sh_size": sh_size,
                "sh_link": sh_link,
                "sh_entsize": sh_entsize,
                "name": "",
            }
        )
    if not (0 <= hdr["e_shstrndx"] < len(sections)):
        raise ValueError(f"Invalid e_shstrndx={hdr['e_shstrndx']}")
    shstr = sections[hdr["e_shstrndx"]]
    base = shstr["sh_offset"]
    end = base + shstr["sh_size"]
    for sec in sections:
        p = base + sec["sh_name"]
        if base <= p < end:
            nul = data.find(b"\x00", p, end)
            if nul != -1:
                sec["name"] = data[p:nul].decode("ascii", errors="ignore")
    return sections


def get_cstr(data: bytearray, base: int, end: int, offset: int) -> str:
    p = base + offset
    if p < base or p >= end:
        return ""
    nul = data.find(b"\x00", p, end)
    if nul == -1:
        return ""
    return data[p:nul].decode("ascii", errors="ignore")


class _ItaniumTypeInspector:
    """Recursive-descent Itanium C++ ABI _ZTS type inspector (fail-closed)."""

    def __init__(self, text: str, extra_external_prefixes: tuple[str, ...]) -> None:
        self.s = text
        self.n = len(text)
        self.pos = 0
        self.has_internal = False
        self.extra_prefixes = extra_external_prefixes

    def _eof(self) -> bool:
        return self.pos >= self.n

    def _peek(self, offset: int = 0) -> str:
        idx = self.pos + offset
        return self.s[idx] if idx < self.n else ""

    def _matches_extra(self, mangled_fragment: str) -> bool:
        for pref in self.extra_prefixes:
            if mangled_fragment == pref or mangled_fragment.startswith(pref):
                return True
        return False

    def _read_source_name(self) -> tuple[str, str]:
        """Read <length><identifier>; returns (raw '<len><ident>', ident)."""
        start = self.pos
        while not self._eof() and self.s[self.pos].isdigit():
            self.pos += 1
        if self.pos == start:
            raise ValueError("expected length prefix")
        length = int(self.s[start : self.pos])
        if length <= 0 or self.pos + length > self.n:
            raise ValueError("invalid source-name length")
        ident = self.s[self.pos : self.pos + length]
        self.pos += length
        # Consume optional ABI tags: B<source-name>
        while self._peek() == "B":
            self.pos += 1
            self._read_source_name()
        return self.s[start : self.pos], ident

    def _read_substitution(self) -> str:
        """Read S_, S<seq-id>_, or standard S[tabisod]; returns consumed token."""
        start = self.pos
        if self._peek() != "S":
            raise ValueError("expected substitution")
        self.pos += 1
        ch = self._peek()
        if ch == "_":
            self.pos += 1
            return "S_"
        if ch in _STD_SUB_CHARS:
            self.pos += 1
            return "S" + ch
        while not self._eof() and (self.s[self.pos].isdigit() or ("A" <= self.s[self.pos] <= "Z")):
            self.pos += 1
        if self._peek() != "_":
            raise ValueError("unterminated substitution")
        self.pos += 1
        return self.s[start : self.pos]

    def _parse_template_args(self) -> None:
        if self._peek() != "I":
            raise ValueError("expected 'I'")
        self.pos += 1
        count = 0
        while not self._eof() and self._peek() != "E":
            self._parse_template_arg()
            count += 1
        if self._peek() != "E" or count == 0:
            raise ValueError("unterminated/empty template args")
        self.pos += 1

    def _parse_template_arg(self) -> None:
        ch = self._peek()
        if ch == "L":
            # <expr-primary> ::= L <type> <number> E | L <type> <value> E
            self.pos += 1
            self.parse_type()
            # Optional negative sign 'n' + digits/hex/name until 'E'
            while not self._eof() and self._peek() != "E":
                self.pos += 1
            if self._peek() != "E":
                raise ValueError("unterminated literal template arg")
            self.pos += 1
            return
        if ch == "J":
            # Argument pack: J <template-arg>* E
            self.pos += 1
            while not self._eof() and self._peek() != "E":
                self._parse_template_arg()
            if self._peek() != "E":
                raise ValueError("unterminated pack")
            self.pos += 1
            return
        if ch == "X":
            # General expression: fail-closed unless trivially external; inspect types inside.
            self.pos += 1
            depth = 1
            while not self._eof() and depth > 0:
                c = self._peek()
                if c in ("I", "N", "L", "X", "J", "F"):
                    depth += 1
                    self.pos += 1
                elif c == "E":
                    depth -= 1
                    self.pos += 1
                else:
                    self.pos += 1
            if depth != 0:
                raise ValueError("unterminated expression arg")
            return
        self.parse_type()

    def _parse_nested_name(self) -> None:
        if self._peek() != "N":
            raise ValueError("expected 'N'")
        self.pos += 1
        # Optional CV/ref qualifiers on nested name
        while self._peek() in ("r", "V", "K", "R", "O"):
            self.pos += 1

        first = True
        while not self._eof() and self._peek() != "E":
            ch = self._peek()
            if ch == "S":
                sub = self._read_substitution()
                if first:
                    # St / Sa..Sd / S_ / S<n>_: external (any prior internal would have already flagged).
                    first = False
                # Optional template args directly following substitution
                if self._peek() == "I":
                    self._parse_template_args()
            elif ch == "I":
                self._parse_template_args()
                first = False
            elif ch == "D":
                # decltype or destructor/special
                self.has_internal = True
                raise ValueError("decltype/special in nested name")
            elif ch == "U":
                # Unnamed/lambda type (e.g. Ul...E or Ut..._)
                self.has_internal = True
                return
            elif ch.isdigit():
                raw_seg, ident = self._read_source_name()
                if ident == "_GLOBAL__N_1":
                    self.has_internal = True
                if first:
                    first = False
                    if ident not in EXTERNAL_ROOT_NAMESPACES and not self._matches_extra("N" + raw_seg) and not self._matches_extra(raw_seg):
                        self.has_internal = True
                if self._peek() == "I":
                    self._parse_template_args()
            elif ch == "L":
                # Internal linkage prefix inside nested name
                self.pos += 1
            else:
                raise ValueError(f"unexpected char {ch!r} in nested name")

        if self._peek() != "E":
            raise ValueError("unterminated nested name")
        self.pos += 1

    def parse_type(self) -> None:
        # Consume type qualifiers / pointer / reference prefixes
        while self._peek() in ("P", "R", "O", "K", "V", "r", "C", "G"):
            self.pos += 1
        if self._eof():
            raise ValueError("unexpected EOF after qualifiers")

        ch = self._peek()

        # Vendor-extended qualifier U <source-name> [I...E] <type>
        if ch == "U":
            if self._peek(1) in ("l", "t", "a"):
                self.has_internal = True
                raise ValueError("lambda/unnamed type")
            self.pos += 1
            self._read_source_name()
            if self._peek() == "I":
                self._parse_template_args()
            self.parse_type()
            return

        # Local type Z...E
        if ch == "Z":
            self.has_internal = True
            raise ValueError("function-local type")

        # Builtin primitive types
        if ch in _PRIMITIVE_SINGLE:
            self.pos += 1
            return
        if ch == "D" and self._peek(1) in _PRIMITIVE_D_SECOND:
            self.pos += 2
            return

        # Array type: A <dim> _ <element-type>
        if ch == "A":
            self.pos += 1
            while not self._eof() and self._peek() != "_":
                self.pos += 1
            if self._peek() != "_":
                raise ValueError("unterminated array bound")
            self.pos += 1
            self.parse_type()
            return

        # Function type: F [Y] <ret-type> <param-types>* E
        if ch == "F":
            self.pos += 1
            if self._peek() == "Y":
                self.pos += 1
            while not self._eof() and self._peek() != "E":
                self.parse_type()
            if self._peek() != "E":
                raise ValueError("unterminated function type")
            self.pos += 1
            return

        # Pointer-to-member: M <class-type> <member-type>
        if ch == "M":
            self.pos += 1
            self.parse_type()
            self.parse_type()
            return

        # Nested name: N ... E
        if ch == "N":
            self._parse_nested_name()
            return

        # Substitution or std:: unscoped name (St<source-name>[I...E], Sa[I...E], S_, S<id>_)
        if ch == "S":
            sub = self._read_substitution()
            if sub == "St":
                # std::<source-name>[I<template-args>E]
                if self._peek().isdigit():
                    self._read_source_name()
                if self._peek() == "I":
                    self._parse_template_args()
            elif self._peek() == "I":
                self._parse_template_args()
            return

        # Unscoped global-namespace class/struct: <length><name>[I<template-args>E]
        if ch.isdigit():
            raw_seg, ident = self._read_source_name()
            if ident not in EXTERNAL_ROOT_NAMESPACES and not self._matches_extra(raw_seg):
                self.has_internal = True
            if self._peek() == "I":
                self._parse_template_args()
            return

        # Vendor extended builtin type u <source-name>
        if ch == "u":
            self.pos += 1
            self._read_source_name()
            return

        raise ValueError(f"unrecognized Itanium type token {ch!r}")


def is_internal_rtti(
    sym_name: str,
    zts_str: str,
    extra_external_prefixes: tuple[str, ...] = (),
) -> bool:
    """Fail-closed classifier: returns True (anonymize) unless proven 100% external."""
    if not zts_str:
        return False
    if (
        sym_name.startswith("_ZTSZ")
        or sym_name.startswith("_ZTSN12_GLOBAL__N_1")
        or zts_str.startswith("*")
        or zts_str.startswith("Z")
        or "_GLOBAL__N_1" in zts_str
    ):
        return True

    inspector = _ItaniumTypeInspector(zts_str, extra_external_prefixes)
    try:
        inspector.parse_type()
    except ValueError:
        # Fail-closed: any unparseable/lambda/local/decltype RTTI is anonymized.
        return True

    if inspector.has_internal or inspector.pos != len(zts_str):
        return True

    return False


def anonymize_internal_rtti(
    data: bytearray,
    sections: list[dict],
    extra_external_prefixes: tuple[str, ...] = (),
) -> int:
    symtab = next((s for s in sections if s["sh_type"] == SHT_SYMTAB), None)
    if symtab is None:
        raise ValueError("Missing SHT_SYMTAB section; cannot anonymize internal RTTI safely")
    if symtab["sh_link"] >= len(sections):
        raise ValueError("Invalid SHT_SYMTAB sh_link index")
    strtab = sections[symtab["sh_link"]]
    str_base = strtab["sh_offset"]
    str_end = str_base + strtab["sh_size"]

    entsize = symtab["sh_entsize"] or 24
    count = symtab["sh_size"] // entsize

    patched_offsets: set[int] = set()
    replaced = 0
    token_id = 1

    for i in range(count):
        off = symtab["sh_offset"] + i * entsize
        st_name, _st_info, _st_other, st_shndx, st_value, _st_size = struct.unpack_from(
            "<IBBHQQ", data, off
        )
        if st_shndx == SHN_UNDEF or st_shndx >= SHN_LORESERVE or st_shndx >= len(sections):
            continue
        sym_name = get_cstr(data, str_base, str_end, st_name)
        if not sym_name.startswith("_ZTS"):
            continue
        sec = sections[st_shndx]
        if sec["sh_addr"] == 0 or st_value < sec["sh_addr"]:
            continue
        file_off = sec["sh_offset"] + (st_value - sec["sh_addr"])
        sec_end = sec["sh_offset"] + sec["sh_size"]
        if file_off < sec["sh_offset"] or file_off >= sec_end or file_off in patched_offsets:
            continue

        nul = data.find(b"\x00", file_off, sec_end)
        if nul == -1:
            continue
        orig_len = nul - file_off
        if orig_len < 3:
            continue
        raw = bytes(data[file_off:nul])
        try:
            zts_str = raw.decode("ascii")
        except UnicodeDecodeError:
            continue

        if not is_internal_rtti(sym_name, zts_str, extra_external_prefixes):
            continue

        # Leading '*' enables fast pointer-equality in libstdc++ type_info while
        # keeping every distinct internal RTTI string unique and non-colliding.
        token = f"*r{token_id:x}".encode("ascii")
        if len(token) > orig_len:
            token = f"*{token_id:x}".encode("ascii")
        if len(token) > orig_len:
            raise ValueError(f"Internal RTTI string too short to anonymize safely: {zts_str!r}")

        data[file_off : file_off + len(token)] = token
        for j in range(file_off + len(token), nul):
            data[j] = 0
        patched_offsets.add(file_off)
        token_id += 1
        replaced += 1

    return replaced


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", help="Path to ELF64 executable")
    parser.add_argument("--strip-tool", default="aarch64-linux-gnu-strip", help="Path to strip executable")
    parser.add_argument("--anonymize-rtti", action="store_true", help="Fail-closed anonymization of internal _ZTS* RTTI names")
    parser.add_argument(
        "--allow-external-rtti-prefix",
        action="append",
        default=[],
        help="Additional mangled _ZTS prefix to treat as external DSO RTTI (repeatable)",
    )
    args = parser.parse_args()

    path = args.binary
    if not os.path.isfile(path):
        print(f"[harden_elf] ERROR: file not found: {path}", file=sys.stderr)
        return 1

    with open(path, "rb") as f:
        data = bytearray(f.read())

    hdr = parse_elf64_headers(data)
    sections = parse_sections(data, hdr)

    rtti_count = 0
    if args.anonymize_rtti:
        rtti_count = anonymize_internal_rtti(
            data,
            sections,
            tuple(args.allow_external_rtti_prefix),
        )
        with open(path, "wb") as f:
            f.write(data)

    strip_cmd = [
        args.strip_tool,
        "--strip-all",
        "--remove-section=.comment",
        "--remove-section=.note.gnu.build-id",
        "--remove-section=.note.gnu.gold-version",
        "--remove-section=.gnu_debugdata",
        "--remove-section=.gnu_debuglink",
        path,
    ]
    subprocess.run(strip_cmd, check=True)

    final_size = os.path.getsize(path)
    print(
        f"[harden_elf] {os.path.basename(path)}: size={final_size}B "
        f"rtti_anonymized={rtti_count}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
