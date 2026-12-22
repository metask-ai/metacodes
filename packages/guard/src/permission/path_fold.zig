const std = @import("std");

pub const nonascii_run: u8 = 0x80;

const run_key: []const u8 = &.{nonascii_run};

const Entry = struct { cp: u21, key: []const u8 };

const entries = [_]Entry{
    .{ .cp = 0xC0, .key = "a\x80" },
    .{ .cp = 0xC1, .key = "a\x80" },
    .{ .cp = 0xC2, .key = "a\x80" },
    .{ .cp = 0xC3, .key = "a\x80" },
    .{ .cp = 0xC4, .key = "a\x80" },
    .{ .cp = 0xC5, .key = "a\x80" },
    .{ .cp = 0xC7, .key = "c\x80" },
    .{ .cp = 0xC8, .key = "e\x80" },
    .{ .cp = 0xC9, .key = "e\x80" },
    .{ .cp = 0xCA, .key = "e\x80" },
    .{ .cp = 0xCB, .key = "e\x80" },
    .{ .cp = 0xCC, .key = "i\x80" },
    .{ .cp = 0xCD, .key = "i\x80" },
    .{ .cp = 0xCE, .key = "i\x80" },
    .{ .cp = 0xCF, .key = "i\x80" },
    .{ .cp = 0xD1, .key = "n\x80" },
    .{ .cp = 0xD2, .key = "o\x80" },
    .{ .cp = 0xD3, .key = "o\x80" },
    .{ .cp = 0xD4, .key = "o\x80" },
    .{ .cp = 0xD5, .key = "o\x80" },
    .{ .cp = 0xD6, .key = "o\x80" },
    .{ .cp = 0xD9, .key = "u\x80" },
    .{ .cp = 0xDA, .key = "u\x80" },
    .{ .cp = 0xDB, .key = "u\x80" },
    .{ .cp = 0xDC, .key = "u\x80" },
    .{ .cp = 0xDD, .key = "y\x80" },
    .{ .cp = 0xDF, .key = "ss" },
    .{ .cp = 0xE0, .key = "a\x80" },
    .{ .cp = 0xE1, .key = "a\x80" },
    .{ .cp = 0xE2, .key = "a\x80" },
    .{ .cp = 0xE3, .key = "a\x80" },
    .{ .cp = 0xE4, .key = "a\x80" },
    .{ .cp = 0xE5, .key = "a\x80" },
    .{ .cp = 0xE7, .key = "c\x80" },
    .{ .cp = 0xE8, .key = "e\x80" },
    .{ .cp = 0xE9, .key = "e\x80" },
    .{ .cp = 0xEA, .key = "e\x80" },
    .{ .cp = 0xEB, .key = "e\x80" },
    .{ .cp = 0xEC, .key = "i\x80" },
    .{ .cp = 0xED, .key = "i\x80" },
    .{ .cp = 0xEE, .key = "i\x80" },
    .{ .cp = 0xEF, .key = "i\x80" },
    .{ .cp = 0xF1, .key = "n\x80" },
    .{ .cp = 0xF2, .key = "o\x80" },
    .{ .cp = 0xF3, .key = "o\x80" },
    .{ .cp = 0xF4, .key = "o\x80" },
    .{ .cp = 0xF5, .key = "o\x80" },
    .{ .cp = 0xF6, .key = "o\x80" },
    .{ .cp = 0xF9, .key = "u\x80" },
    .{ .cp = 0xFA, .key = "u\x80" },
    .{ .cp = 0xFB, .key = "u\x80" },
    .{ .cp = 0xFC, .key = "u\x80" },
    .{ .cp = 0xFD, .key = "y\x80" },
    .{ .cp = 0xFF, .key = "y\x80" },
    .{ .cp = 0x100, .key = "a\x80" },
    .{ .cp = 0x101, .key = "a\x80" },
    .{ .cp = 0x102, .key = "a\x80" },
    .{ .cp = 0x103, .key = "a\x80" },
    .{ .cp = 0x104, .key = "a\x80" },
    .{ .cp = 0x105, .key = "a\x80" },
    .{ .cp = 0x106, .key = "c\x80" },
    .{ .cp = 0x107, .key = "c\x80" },
    .{ .cp = 0x108, .key = "c\x80" },
    .{ .cp = 0x109, .key = "c\x80" },
    .{ .cp = 0x10A, .key = "c\x80" },
    .{ .cp = 0x10B, .key = "c\x80" },
    .{ .cp = 0x10C, .key = "c\x80" },
    .{ .cp = 0x10D, .key = "c\x80" },
    .{ .cp = 0x10E, .key = "d\x80" },
    .{ .cp = 0x10F, .key = "d\x80" },
    .{ .cp = 0x112, .key = "e\x80" },
    .{ .cp = 0x113, .key = "e\x80" },
    .{ .cp = 0x114, .key = "e\x80" },
    .{ .cp = 0x115, .key = "e\x80" },
    .{ .cp = 0x116, .key = "e\x80" },
    .{ .cp = 0x117, .key = "e\x80" },
    .{ .cp = 0x118, .key = "e\x80" },
    .{ .cp = 0x119, .key = "e\x80" },
    .{ .cp = 0x11A, .key = "e\x80" },
    .{ .cp = 0x11B, .key = "e\x80" },
    .{ .cp = 0x11C, .key = "g\x80" },
    .{ .cp = 0x11D, .key = "g\x80" },
    .{ .cp = 0x11E, .key = "g\x80" },
    .{ .cp = 0x11F, .key = "g\x80" },
    .{ .cp = 0x120, .key = "g\x80" },
    .{ .cp = 0x121, .key = "g\x80" },
    .{ .cp = 0x122, .key = "g\x80" },
    .{ .cp = 0x123, .key = "g\x80" },
    .{ .cp = 0x124, .key = "h\x80" },
    .{ .cp = 0x125, .key = "h\x80" },
    .{ .cp = 0x128, .key = "i\x80" },
    .{ .cp = 0x129, .key = "i\x80" },
    .{ .cp = 0x12A, .key = "i\x80" },
    .{ .cp = 0x12B, .key = "i\x80" },
    .{ .cp = 0x12C, .key = "i\x80" },
    .{ .cp = 0x12D, .key = "i\x80" },
    .{ .cp = 0x12E, .key = "i\x80" },
    .{ .cp = 0x12F, .key = "i\x80" },
    .{ .cp = 0x130, .key = "i" },
    .{ .cp = 0x131, .key = "i" },
    .{ .cp = 0x134, .key = "j\x80" },
    .{ .cp = 0x135, .key = "j\x80" },
    .{ .cp = 0x136, .key = "k\x80" },
    .{ .cp = 0x137, .key = "k\x80" },
    .{ .cp = 0x139, .key = "l\x80" },
    .{ .cp = 0x13A, .key = "l\x80" },
    .{ .cp = 0x13B, .key = "l\x80" },
    .{ .cp = 0x13C, .key = "l\x80" },
    .{ .cp = 0x13D, .key = "l\x80" },
    .{ .cp = 0x13E, .key = "l\x80" },
    .{ .cp = 0x143, .key = "n\x80" },
    .{ .cp = 0x144, .key = "n\x80" },
    .{ .cp = 0x145, .key = "n\x80" },
    .{ .cp = 0x146, .key = "n\x80" },
    .{ .cp = 0x147, .key = "n\x80" },
    .{ .cp = 0x148, .key = "n\x80" },
    .{ .cp = 0x149, .key = "\x80n" },
    .{ .cp = 0x14C, .key = "o\x80" },
    .{ .cp = 0x14D, .key = "o\x80" },
    .{ .cp = 0x14E, .key = "o\x80" },
    .{ .cp = 0x14F, .key = "o\x80" },
    .{ .cp = 0x150, .key = "o\x80" },
    .{ .cp = 0x151, .key = "o\x80" },
    .{ .cp = 0x154, .key = "r\x80" },
    .{ .cp = 0x155, .key = "r\x80" },
    .{ .cp = 0x156, .key = "r\x80" },
    .{ .cp = 0x157, .key = "r\x80" },
    .{ .cp = 0x158, .key = "r\x80" },
    .{ .cp = 0x159, .key = "r\x80" },
    .{ .cp = 0x15A, .key = "s\x80" },
    .{ .cp = 0x15B, .key = "s\x80" },
    .{ .cp = 0x15C, .key = "s\x80" },
    .{ .cp = 0x15D, .key = "s\x80" },
    .{ .cp = 0x15E, .key = "s\x80" },
    .{ .cp = 0x15F, .key = "s\x80" },
    .{ .cp = 0x160, .key = "s\x80" },
    .{ .cp = 0x161, .key = "s\x80" },
    .{ .cp = 0x162, .key = "t\x80" },
    .{ .cp = 0x163, .key = "t\x80" },
    .{ .cp = 0x164, .key = "t\x80" },
    .{ .cp = 0x165, .key = "t\x80" },
    .{ .cp = 0x168, .key = "u\x80" },
    .{ .cp = 0x169, .key = "u\x80" },
    .{ .cp = 0x16A, .key = "u\x80" },
    .{ .cp = 0x16B, .key = "u\x80" },
    .{ .cp = 0x16C, .key = "u\x80" },
    .{ .cp = 0x16D, .key = "u\x80" },
    .{ .cp = 0x16E, .key = "u\x80" },
    .{ .cp = 0x16F, .key = "u\x80" },
    .{ .cp = 0x170, .key = "u\x80" },
    .{ .cp = 0x171, .key = "u\x80" },
    .{ .cp = 0x172, .key = "u\x80" },
    .{ .cp = 0x173, .key = "u\x80" },
    .{ .cp = 0x174, .key = "w\x80" },
    .{ .cp = 0x175, .key = "w\x80" },
    .{ .cp = 0x176, .key = "y\x80" },
    .{ .cp = 0x177, .key = "y\x80" },
    .{ .cp = 0x178, .key = "y\x80" },
    .{ .cp = 0x179, .key = "z\x80" },
    .{ .cp = 0x17A, .key = "z\x80" },
    .{ .cp = 0x17B, .key = "z\x80" },
    .{ .cp = 0x17C, .key = "z\x80" },
    .{ .cp = 0x17D, .key = "z\x80" },
    .{ .cp = 0x17E, .key = "z\x80" },
    .{ .cp = 0x17F, .key = "s" },
    .{ .cp = 0x1A0, .key = "o\x80" },
    .{ .cp = 0x1A1, .key = "o\x80" },
    .{ .cp = 0x1AF, .key = "u\x80" },
    .{ .cp = 0x1B0, .key = "u\x80" },
    .{ .cp = 0x1CD, .key = "a\x80" },
    .{ .cp = 0x1CE, .key = "a\x80" },
    .{ .cp = 0x1CF, .key = "i\x80" },
    .{ .cp = 0x1D0, .key = "i\x80" },
    .{ .cp = 0x1D1, .key = "o\x80" },
    .{ .cp = 0x1D2, .key = "o\x80" },
    .{ .cp = 0x1D3, .key = "u\x80" },
    .{ .cp = 0x1D4, .key = "u\x80" },
    .{ .cp = 0x1D5, .key = "u\x80" },
    .{ .cp = 0x1D6, .key = "u\x80" },
    .{ .cp = 0x1D7, .key = "u\x80" },
    .{ .cp = 0x1D8, .key = "u\x80" },
    .{ .cp = 0x1D9, .key = "u\x80" },
    .{ .cp = 0x1DA, .key = "u\x80" },
    .{ .cp = 0x1DB, .key = "u\x80" },
    .{ .cp = 0x1DC, .key = "u\x80" },
    .{ .cp = 0x1DE, .key = "a\x80" },
    .{ .cp = 0x1DF, .key = "a\x80" },
    .{ .cp = 0x1E0, .key = "a\x80" },
    .{ .cp = 0x1E1, .key = "a\x80" },
    .{ .cp = 0x1E6, .key = "g\x80" },
    .{ .cp = 0x1E7, .key = "g\x80" },
    .{ .cp = 0x1E8, .key = "k\x80" },
    .{ .cp = 0x1E9, .key = "k\x80" },
    .{ .cp = 0x1EA, .key = "o\x80" },
    .{ .cp = 0x1EB, .key = "o\x80" },
    .{ .cp = 0x1EC, .key = "o\x80" },
    .{ .cp = 0x1ED, .key = "o\x80" },
    .{ .cp = 0x1F0, .key = "j\x80" },
    .{ .cp = 0x1F4, .key = "g\x80" },
    .{ .cp = 0x1F5, .key = "g\x80" },
    .{ .cp = 0x1F8, .key = "n\x80" },
    .{ .cp = 0x1F9, .key = "n\x80" },
    .{ .cp = 0x1FA, .key = "a\x80" },
    .{ .cp = 0x1FB, .key = "a\x80" },
    .{ .cp = 0x200, .key = "a\x80" },
    .{ .cp = 0x201, .key = "a\x80" },
    .{ .cp = 0x202, .key = "a\x80" },
    .{ .cp = 0x203, .key = "a\x80" },
    .{ .cp = 0x204, .key = "e\x80" },
    .{ .cp = 0x205, .key = "e\x80" },
    .{ .cp = 0x206, .key = "e\x80" },
    .{ .cp = 0x207, .key = "e\x80" },
    .{ .cp = 0x208, .key = "i\x80" },
    .{ .cp = 0x209, .key = "i\x80" },
    .{ .cp = 0x20A, .key = "i\x80" },
    .{ .cp = 0x20B, .key = "i\x80" },
    .{ .cp = 0x20C, .key = "o\x80" },
    .{ .cp = 0x20D, .key = "o\x80" },
    .{ .cp = 0x20E, .key = "o\x80" },
    .{ .cp = 0x20F, .key = "o\x80" },
    .{ .cp = 0x210, .key = "r\x80" },
    .{ .cp = 0x211, .key = "r\x80" },
    .{ .cp = 0x212, .key = "r\x80" },
    .{ .cp = 0x213, .key = "r\x80" },
    .{ .cp = 0x214, .key = "u\x80" },
    .{ .cp = 0x215, .key = "u\x80" },
    .{ .cp = 0x216, .key = "u\x80" },
    .{ .cp = 0x217, .key = "u\x80" },
    .{ .cp = 0x218, .key = "s\x80" },
    .{ .cp = 0x219, .key = "s\x80" },
    .{ .cp = 0x21A, .key = "t\x80" },
    .{ .cp = 0x21B, .key = "t\x80" },
    .{ .cp = 0x21E, .key = "h\x80" },
    .{ .cp = 0x21F, .key = "h\x80" },
    .{ .cp = 0x226, .key = "a\x80" },
    .{ .cp = 0x227, .key = "a\x80" },
    .{ .cp = 0x228, .key = "e\x80" },
    .{ .cp = 0x229, .key = "e\x80" },
    .{ .cp = 0x22A, .key = "o\x80" },
    .{ .cp = 0x22B, .key = "o\x80" },
    .{ .cp = 0x22C, .key = "o\x80" },
    .{ .cp = 0x22D, .key = "o\x80" },
    .{ .cp = 0x22E, .key = "o\x80" },
    .{ .cp = 0x22F, .key = "o\x80" },
    .{ .cp = 0x230, .key = "o\x80" },
    .{ .cp = 0x231, .key = "o\x80" },
    .{ .cp = 0x232, .key = "y\x80" },
    .{ .cp = 0x233, .key = "y\x80" },
    .{ .cp = 0x37E, .key = ";" },
    .{ .cp = 0x1E00, .key = "a\x80" },
    .{ .cp = 0x1E01, .key = "a\x80" },
    .{ .cp = 0x1E02, .key = "b\x80" },
    .{ .cp = 0x1E03, .key = "b\x80" },
    .{ .cp = 0x1E04, .key = "b\x80" },
    .{ .cp = 0x1E05, .key = "b\x80" },
    .{ .cp = 0x1E06, .key = "b\x80" },
    .{ .cp = 0x1E07, .key = "b\x80" },
    .{ .cp = 0x1E08, .key = "c\x80" },
    .{ .cp = 0x1E09, .key = "c\x80" },
    .{ .cp = 0x1E0A, .key = "d\x80" },
    .{ .cp = 0x1E0B, .key = "d\x80" },
    .{ .cp = 0x1E0C, .key = "d\x80" },
    .{ .cp = 0x1E0D, .key = "d\x80" },
    .{ .cp = 0x1E0E, .key = "d\x80" },
    .{ .cp = 0x1E0F, .key = "d\x80" },
    .{ .cp = 0x1E10, .key = "d\x80" },
    .{ .cp = 0x1E11, .key = "d\x80" },
    .{ .cp = 0x1E12, .key = "d\x80" },
    .{ .cp = 0x1E13, .key = "d\x80" },
    .{ .cp = 0x1E14, .key = "e\x80" },
    .{ .cp = 0x1E15, .key = "e\x80" },
    .{ .cp = 0x1E16, .key = "e\x80" },
    .{ .cp = 0x1E17, .key = "e\x80" },
    .{ .cp = 0x1E18, .key = "e\x80" },
    .{ .cp = 0x1E19, .key = "e\x80" },
    .{ .cp = 0x1E1A, .key = "e\x80" },
    .{ .cp = 0x1E1B, .key = "e\x80" },
    .{ .cp = 0x1E1C, .key = "e\x80" },
    .{ .cp = 0x1E1D, .key = "e\x80" },
    .{ .cp = 0x1E1E, .key = "f\x80" },
    .{ .cp = 0x1E1F, .key = "f\x80" },
    .{ .cp = 0x1E20, .key = "g\x80" },
    .{ .cp = 0x1E21, .key = "g\x80" },
    .{ .cp = 0x1E22, .key = "h\x80" },
    .{ .cp = 0x1E23, .key = "h\x80" },
    .{ .cp = 0x1E24, .key = "h\x80" },
    .{ .cp = 0x1E25, .key = "h\x80" },
    .{ .cp = 0x1E26, .key = "h\x80" },
    .{ .cp = 0x1E27, .key = "h\x80" },
    .{ .cp = 0x1E28, .key = "h\x80" },
    .{ .cp = 0x1E29, .key = "h\x80" },
    .{ .cp = 0x1E2A, .key = "h\x80" },
    .{ .cp = 0x1E2B, .key = "h\x80" },
    .{ .cp = 0x1E2C, .key = "i\x80" },
    .{ .cp = 0x1E2D, .key = "i\x80" },
    .{ .cp = 0x1E2E, .key = "i\x80" },
    .{ .cp = 0x1E2F, .key = "i\x80" },
    .{ .cp = 0x1E30, .key = "k\x80" },
    .{ .cp = 0x1E31, .key = "k\x80" },
    .{ .cp = 0x1E32, .key = "k\x80" },
    .{ .cp = 0x1E33, .key = "k\x80" },
    .{ .cp = 0x1E34, .key = "k\x80" },
    .{ .cp = 0x1E35, .key = "k\x80" },
    .{ .cp = 0x1E36, .key = "l\x80" },
    .{ .cp = 0x1E37, .key = "l\x80" },
    .{ .cp = 0x1E38, .key = "l\x80" },
    .{ .cp = 0x1E39, .key = "l\x80" },
    .{ .cp = 0x1E3A, .key = "l\x80" },
    .{ .cp = 0x1E3B, .key = "l\x80" },
    .{ .cp = 0x1E3C, .key = "l\x80" },
    .{ .cp = 0x1E3D, .key = "l\x80" },
    .{ .cp = 0x1E3E, .key = "m\x80" },
    .{ .cp = 0x1E3F, .key = "m\x80" },
    .{ .cp = 0x1E40, .key = "m\x80" },
    .{ .cp = 0x1E41, .key = "m\x80" },
    .{ .cp = 0x1E42, .key = "m\x80" },
    .{ .cp = 0x1E43, .key = "m\x80" },
    .{ .cp = 0x1E44, .key = "n\x80" },
    .{ .cp = 0x1E45, .key = "n\x80" },
    .{ .cp = 0x1E46, .key = "n\x80" },
    .{ .cp = 0x1E47, .key = "n\x80" },
    .{ .cp = 0x1E48, .key = "n\x80" },
    .{ .cp = 0x1E49, .key = "n\x80" },
    .{ .cp = 0x1E4A, .key = "n\x80" },
    .{ .cp = 0x1E4B, .key = "n\x80" },
    .{ .cp = 0x1E4C, .key = "o\x80" },
    .{ .cp = 0x1E4D, .key = "o\x80" },
    .{ .cp = 0x1E4E, .key = "o\x80" },
    .{ .cp = 0x1E4F, .key = "o\x80" },
    .{ .cp = 0x1E50, .key = "o\x80" },
    .{ .cp = 0x1E51, .key = "o\x80" },
    .{ .cp = 0x1E52, .key = "o\x80" },
    .{ .cp = 0x1E53, .key = "o\x80" },
    .{ .cp = 0x1E54, .key = "p\x80" },
    .{ .cp = 0x1E55, .key = "p\x80" },
    .{ .cp = 0x1E56, .key = "p\x80" },
    .{ .cp = 0x1E57, .key = "p\x80" },
    .{ .cp = 0x1E58, .key = "r\x80" },
    .{ .cp = 0x1E59, .key = "r\x80" },
    .{ .cp = 0x1E5A, .key = "r\x80" },
    .{ .cp = 0x1E5B, .key = "r\x80" },
    .{ .cp = 0x1E5C, .key = "r\x80" },
    .{ .cp = 0x1E5D, .key = "r\x80" },
    .{ .cp = 0x1E5E, .key = "r\x80" },
    .{ .cp = 0x1E5F, .key = "r\x80" },
    .{ .cp = 0x1E60, .key = "s\x80" },
    .{ .cp = 0x1E61, .key = "s\x80" },
    .{ .cp = 0x1E62, .key = "s\x80" },
    .{ .cp = 0x1E63, .key = "s\x80" },
    .{ .cp = 0x1E64, .key = "s\x80" },
    .{ .cp = 0x1E65, .key = "s\x80" },
    .{ .cp = 0x1E66, .key = "s\x80" },
    .{ .cp = 0x1E67, .key = "s\x80" },
    .{ .cp = 0x1E68, .key = "s\x80" },
    .{ .cp = 0x1E69, .key = "s\x80" },
    .{ .cp = 0x1E6A, .key = "t\x80" },
    .{ .cp = 0x1E6B, .key = "t\x80" },
    .{ .cp = 0x1E6C, .key = "t\x80" },
    .{ .cp = 0x1E6D, .key = "t\x80" },
    .{ .cp = 0x1E6E, .key = "t\x80" },
    .{ .cp = 0x1E6F, .key = "t\x80" },
    .{ .cp = 0x1E70, .key = "t\x80" },
    .{ .cp = 0x1E71, .key = "t\x80" },
    .{ .cp = 0x1E72, .key = "u\x80" },
    .{ .cp = 0x1E73, .key = "u\x80" },
    .{ .cp = 0x1E74, .key = "u\x80" },
    .{ .cp = 0x1E75, .key = "u\x80" },
    .{ .cp = 0x1E76, .key = "u\x80" },
    .{ .cp = 0x1E77, .key = "u\x80" },
    .{ .cp = 0x1E78, .key = "u\x80" },
    .{ .cp = 0x1E79, .key = "u\x80" },
    .{ .cp = 0x1E7A, .key = "u\x80" },
    .{ .cp = 0x1E7B, .key = "u\x80" },
    .{ .cp = 0x1E7C, .key = "v\x80" },
    .{ .cp = 0x1E7D, .key = "v\x80" },
    .{ .cp = 0x1E7E, .key = "v\x80" },
    .{ .cp = 0x1E7F, .key = "v\x80" },
    .{ .cp = 0x1E80, .key = "w\x80" },
    .{ .cp = 0x1E81, .key = "w\x80" },
    .{ .cp = 0x1E82, .key = "w\x80" },
    .{ .cp = 0x1E83, .key = "w\x80" },
    .{ .cp = 0x1E84, .key = "w\x80" },
    .{ .cp = 0x1E85, .key = "w\x80" },
    .{ .cp = 0x1E86, .key = "w\x80" },
    .{ .cp = 0x1E87, .key = "w\x80" },
    .{ .cp = 0x1E88, .key = "w\x80" },
    .{ .cp = 0x1E89, .key = "w\x80" },
    .{ .cp = 0x1E8A, .key = "x\x80" },
    .{ .cp = 0x1E8B, .key = "x\x80" },
    .{ .cp = 0x1E8C, .key = "x\x80" },
    .{ .cp = 0x1E8D, .key = "x\x80" },
    .{ .cp = 0x1E8E, .key = "y\x80" },
    .{ .cp = 0x1E8F, .key = "y\x80" },
    .{ .cp = 0x1E90, .key = "z\x80" },
    .{ .cp = 0x1E91, .key = "z\x80" },
    .{ .cp = 0x1E92, .key = "z\x80" },
    .{ .cp = 0x1E93, .key = "z\x80" },
    .{ .cp = 0x1E94, .key = "z\x80" },
    .{ .cp = 0x1E95, .key = "z\x80" },
    .{ .cp = 0x1E96, .key = "h\x80" },
    .{ .cp = 0x1E97, .key = "t\x80" },
    .{ .cp = 0x1E98, .key = "w\x80" },
    .{ .cp = 0x1E99, .key = "y\x80" },
    .{ .cp = 0x1E9A, .key = "a\x80" },
    .{ .cp = 0x1E9B, .key = "s\x80" },
    .{ .cp = 0x1E9E, .key = "ss" },
    .{ .cp = 0x1EA0, .key = "a\x80" },
    .{ .cp = 0x1EA1, .key = "a\x80" },
    .{ .cp = 0x1EA2, .key = "a\x80" },
    .{ .cp = 0x1EA3, .key = "a\x80" },
    .{ .cp = 0x1EA4, .key = "a\x80" },
    .{ .cp = 0x1EA5, .key = "a\x80" },
    .{ .cp = 0x1EA6, .key = "a\x80" },
    .{ .cp = 0x1EA7, .key = "a\x80" },
    .{ .cp = 0x1EA8, .key = "a\x80" },
    .{ .cp = 0x1EA9, .key = "a\x80" },
    .{ .cp = 0x1EAA, .key = "a\x80" },
    .{ .cp = 0x1EAB, .key = "a\x80" },
    .{ .cp = 0x1EAC, .key = "a\x80" },
    .{ .cp = 0x1EAD, .key = "a\x80" },
    .{ .cp = 0x1EAE, .key = "a\x80" },
    .{ .cp = 0x1EAF, .key = "a\x80" },
    .{ .cp = 0x1EB0, .key = "a\x80" },
    .{ .cp = 0x1EB1, .key = "a\x80" },
    .{ .cp = 0x1EB2, .key = "a\x80" },
    .{ .cp = 0x1EB3, .key = "a\x80" },
    .{ .cp = 0x1EB4, .key = "a\x80" },
    .{ .cp = 0x1EB5, .key = "a\x80" },
    .{ .cp = 0x1EB6, .key = "a\x80" },
    .{ .cp = 0x1EB7, .key = "a\x80" },
    .{ .cp = 0x1EB8, .key = "e\x80" },
    .{ .cp = 0x1EB9, .key = "e\x80" },
    .{ .cp = 0x1EBA, .key = "e\x80" },
    .{ .cp = 0x1EBB, .key = "e\x80" },
    .{ .cp = 0x1EBC, .key = "e\x80" },
    .{ .cp = 0x1EBD, .key = "e\x80" },
    .{ .cp = 0x1EBE, .key = "e\x80" },
    .{ .cp = 0x1EBF, .key = "e\x80" },
    .{ .cp = 0x1EC0, .key = "e\x80" },
    .{ .cp = 0x1EC1, .key = "e\x80" },
    .{ .cp = 0x1EC2, .key = "e\x80" },
    .{ .cp = 0x1EC3, .key = "e\x80" },
    .{ .cp = 0x1EC4, .key = "e\x80" },
    .{ .cp = 0x1EC5, .key = "e\x80" },
    .{ .cp = 0x1EC6, .key = "e\x80" },
    .{ .cp = 0x1EC7, .key = "e\x80" },
    .{ .cp = 0x1EC8, .key = "i\x80" },
    .{ .cp = 0x1EC9, .key = "i\x80" },
    .{ .cp = 0x1ECA, .key = "i\x80" },
    .{ .cp = 0x1ECB, .key = "i\x80" },
    .{ .cp = 0x1ECC, .key = "o\x80" },
    .{ .cp = 0x1ECD, .key = "o\x80" },
    .{ .cp = 0x1ECE, .key = "o\x80" },
    .{ .cp = 0x1ECF, .key = "o\x80" },
    .{ .cp = 0x1ED0, .key = "o\x80" },
    .{ .cp = 0x1ED1, .key = "o\x80" },
    .{ .cp = 0x1ED2, .key = "o\x80" },
    .{ .cp = 0x1ED3, .key = "o\x80" },
    .{ .cp = 0x1ED4, .key = "o\x80" },
    .{ .cp = 0x1ED5, .key = "o\x80" },
    .{ .cp = 0x1ED6, .key = "o\x80" },
    .{ .cp = 0x1ED7, .key = "o\x80" },
    .{ .cp = 0x1ED8, .key = "o\x80" },
    .{ .cp = 0x1ED9, .key = "o\x80" },
    .{ .cp = 0x1EDA, .key = "o\x80" },
    .{ .cp = 0x1EDB, .key = "o\x80" },
    .{ .cp = 0x1EDC, .key = "o\x80" },
    .{ .cp = 0x1EDD, .key = "o\x80" },
    .{ .cp = 0x1EDE, .key = "o\x80" },
    .{ .cp = 0x1EDF, .key = "o\x80" },
    .{ .cp = 0x1EE0, .key = "o\x80" },
    .{ .cp = 0x1EE1, .key = "o\x80" },
    .{ .cp = 0x1EE2, .key = "o\x80" },
    .{ .cp = 0x1EE3, .key = "o\x80" },
    .{ .cp = 0x1EE4, .key = "u\x80" },
    .{ .cp = 0x1EE5, .key = "u\x80" },
    .{ .cp = 0x1EE6, .key = "u\x80" },
    .{ .cp = 0x1EE7, .key = "u\x80" },
    .{ .cp = 0x1EE8, .key = "u\x80" },
    .{ .cp = 0x1EE9, .key = "u\x80" },
    .{ .cp = 0x1EEA, .key = "u\x80" },
    .{ .cp = 0x1EEB, .key = "u\x80" },
    .{ .cp = 0x1EEC, .key = "u\x80" },
    .{ .cp = 0x1EED, .key = "u\x80" },
    .{ .cp = 0x1EEE, .key = "u\x80" },
    .{ .cp = 0x1EEF, .key = "u\x80" },
    .{ .cp = 0x1EF0, .key = "u\x80" },
    .{ .cp = 0x1EF1, .key = "u\x80" },
    .{ .cp = 0x1EF2, .key = "y\x80" },
    .{ .cp = 0x1EF3, .key = "y\x80" },
    .{ .cp = 0x1EF4, .key = "y\x80" },
    .{ .cp = 0x1EF5, .key = "y\x80" },
    .{ .cp = 0x1EF6, .key = "y\x80" },
    .{ .cp = 0x1EF7, .key = "y\x80" },
    .{ .cp = 0x1EF8, .key = "y\x80" },
    .{ .cp = 0x1EF9, .key = "y\x80" },
    .{ .cp = 0x1FEF, .key = "`" },
    .{ .cp = 0x212A, .key = "k" },
    .{ .cp = 0x212B, .key = "a\x80" },
    .{ .cp = 0x2260, .key = "=\x80" },
    .{ .cp = 0x226E, .key = "<\x80" },
    .{ .cp = 0x226F, .key = ">\x80" },
    .{ .cp = 0xFB00, .key = "ff" },
    .{ .cp = 0xFB01, .key = "fi" },
    .{ .cp = 0xFB02, .key = "fl" },
    .{ .cp = 0xFB03, .key = "ffi" },
    .{ .cp = 0xFB04, .key = "ffl" },
    .{ .cp = 0xFB05, .key = "st" },
    .{ .cp = 0xFB06, .key = "st" },
};

comptime {
    @setEvalBranchQuota(100_000);
    for (entries[1..], entries[0 .. entries.len - 1]) |later, earlier| {
        if (later.cp <= earlier.cp) @compileError("path_fold entries must be sorted");
    }
}

fn lookup(cp: u21) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const at = entries[mid].cp;
        if (at == cp) return entries[mid].key;
        if (at < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub const Keys = struct {
    bytes: []const u8,
    index: usize = 0,
    pending: []const u8 = "",
    last: ?u8 = null,

    pub fn init(bytes: []const u8) Keys {
        return .{ .bytes = bytes };
    }

    pub fn next(self: *Keys) ?u8 {
        while (true) {
            while (self.pending.len > 0) {
                const byte = self.pending[0];
                self.pending = self.pending[1..];
                if (byte == nonascii_run and self.last == nonascii_run) continue;
                self.last = byte;
                return byte;
            }
            if (self.index >= self.bytes.len) return null;
            const lead = self.bytes[self.index];
            if (lead < 0x80) {
                self.pending = self.bytes[self.index..][0..1];
                self.index += 1;
                continue;
            }
            const cp = self.decode() orelse {
                self.index += 1;
                self.pending = run_key;
                continue;
            };
            if (cp == 0x307) {
                if (self.last) |prev| if (std.ascii.toLower(prev) == 'i') continue;
            }
            self.pending = lookup(cp) orelse run_key;
        }
    }

    fn decode(self: *Keys) ?u21 {
        const rest = self.bytes[self.index..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return null;
        if (len > rest.len) return null;
        const cp = std.unicode.utf8Decode(rest[0..len]) catch return null;
        self.index += len;
        return cp;
    }
};

pub fn isAscii(bytes: []const u8) bool {
    for (bytes) |byte| if (byte >= 0x80) return false;
    return true;
}

pub fn keyAlloc(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, bytes.len);
    var keys = Keys.init(bytes);
    while (keys.next()) |byte| try out.append(gpa, byte);
    return out.toOwnedSlice(gpa);
}

pub fn eqlFolded(a: []const u8, b: []const u8) bool {
    var left = Keys.init(a);
    var right = Keys.init(b);
    while (true) {
        const l = left.next();
        const r = right.next();
        if (l == null or r == null) return l == null and r == null;
        if (std.ascii.toLower(l.?) != std.ascii.toLower(r.?)) return false;
    }
}

const testing = std.testing;

fn expectKey(expected: []const u8, input: []const u8) !void {
    const got = try keyAlloc(testing.allocator, input);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, expected, got);
}

test "keys fold the names a case-insensitive, normalization-insensitive volume treats as one" {
    try expectKey(".profile", ".pro\u{FB01}le");
    try expectKey("kit", "\u{212A}it");
    try expectKey("strasse", "stra\u{DF}e");
    try expectKey("caf" ++ "e\x80", "caf\u{E9}");
    try expectKey("caf" ++ "e\x80", "cafe\u{301}");
    try expectKey("caf" ++ "e\x80", "caf\u{C9}");
    try expectKey("\x80/a", "\u{434}\u{43E}\u{43A}/a");
    try expectKey("\x80", "\u{AC00}");
    try expectKey("\x80", "\u{1100}\u{1161}");
    try expectKey(".git", ".g\u{130}t");
    try expectKey(".git", ".gI\u{307}t");
    try expectKey("a\x80b", "a\xffb");
    try expectKey("a\x80", "a\xe2\x84");
}

test "eqlFolded treats canonical and case variants alike and keeps distinct names apart" {
    try testing.expect(eqlFolded("caf\u{E9}", "CAFE\u{301}"));
    try testing.expect(eqlFolded(".PRO\u{FB01}LE", ".profile"));
    try testing.expect(eqlFolded("\u{414}\u{43E}\u{43A}", "\u{434}\u{43E}\u{43A}"));
    try testing.expect(!eqlFolded(".env", ".env\u{301}"));
    try testing.expect(!eqlFolded("secret", "s\u{E9}cret"));
    try testing.expect(!eqlFolded("cafe", "caf"));
}
