// Ported from src/baldr/admin.cc and src/tyr/route_serializer_osrm.cc (Valhalla 3.9.3).
//! What the OSRM format says about a country.
const std = @import("std");

/// ISO 3166-1 alpha-2 codes in order, each followed by its alpha-3 code.
const codes =
    "ADAND AEARE AFAFG AGATG AIAIA ALALB AMARM ANANT AOAGO AQATA ARARG ASASM ATAUT AUAUS AWABW AXALA AZAZE BABIH " ++
    "BBBRB BDBGD BEBEL BFBFA BGBGR BHBHR BIBDI BJBEN BLBLM BMBMU BNBRN BOBOL BQBES BRBRA BSBHS BTBTN BVBVT BWBWA " ++
    "BYBLR BZBLZ CACAN CCCCK CDCOD CFCAF CGCOG CHCHE CICIV CKCOK CLCHL CMCMR CNCHN COCOL CRCRI CSSCG CUCUB CVCPV " ++
    "CWCUW CXCXR CYCYP CZCZE DEDEU DJDJI DKDNK DMDMA DODOM DZDZA ECECU EEEST EGEGY EHESH ERERI ESESP ETETH FIFIN " ++
    "FJFJI FKFLK FMFSM FOFRO FRFRA GAGAB GBGBR GDGRD GEGEO GFGUF GGGGY GHGHA GIGIB GLGRL GMGMB GNGIN GPGLP GQGNQ " ++
    "GRGRC GSSGS GTGTM GUGUM GWGNB GYGUY HKHKG HMHMD HNHND HRHRV HTHTI HUHUN IDIDN IEIRL ILISR IMIMN ININD IOIOT " ++
    "IQIRQ IRIRN ISISL ITITA JEJEY JMJAM JOJOR JPJPN KEKEN KGKGZ KHKHM KIKIR KMCOM KNKNA KPPRK KRKOR KWKWT KYCYM " ++
    "KZKAZ LALAO LBLBN LCLCA LILIE LKLKA LRLBR LSLSO LTLTU LULUX LVLVA LYLBY MAMAR MCMCO MDMDA MEMNE MFMAF MGMDG " ++
    "MHMHL MKMKD MLMLI MMMMR MNMNG MOMAC MPMNP MQMTQ MRMRT MSMSR MTMLT MUMUS MVMDV MWMWI MXMEX MYMYS MZMOZ NANAM " ++
    "NCNCL NENER NFNFK NGNGA NINIC NLNLD NONOR NPNPL NRNRU NUNIU NZNZL OMOMN PAPAN PEPER PFPYF PGPNG PHPHL PKPAK " ++
    "PLPOL PMSPM PNPCN PRPRI PSPSE PTPRT PWPLW PYPRY QAQAT REREU ROROU RSSRB RURUS RWRWA SASAU SBSLB SCSYC SDSDN " ++
    "SESWE SGSGP SHSHN SISVN SJSJM SKSVK SLSLE SMSMR SNSEN SOSOM SRSUR SSSSD STSTP SVSLV SXSXM SYSYR SZSWZ TCTCA " ++
    "TDTCD TFATF TGTGO THTHA TJTJK TKTKL TLTLS TMTKM TNTUN TOTON TRTUR TTTTO TVTUV TWTWN TZTZA UAUKR UGUGA UMUMI " ++
    "USUSA UYURY UZUZB VAVAT VCVCT VEVEN VGVGB VIVIR VNVNM VUVUT WFWLF WSWSM XKXKX YEYEM YTMYT ZAZAF ZMZMB ZWZWE";

/// The three-letter code of a country, or null for an unknown one.
pub fn alpha3(country: []const u8) ?[]const u8 {
    if (country.len != 2) return null;
    var low: usize = 0;
    var high: usize = (codes.len + 1) / 6;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const entry = codes[mid * 6 ..][0..5];
        switch (std.mem.order(u8, entry[0..2], country)) {
            .eq => return entry[2..],
            .lt => low = mid + 1,
            .gt => high = mid,
        }
    }
    return null;
}

pub const SpeedLimit = struct { sign: []const u8 = "vienna", unit: []const u8 = "km/h" };

/// The style of speed limit signs, and the unit they are in.
pub fn speedLimit(country: []const u8) SpeedLimit {
    if (country.len != 2) return .{};
    return switch (code(country[0..2])) {
        code("AG"), code("AI"), code("AS"), code("BS"), code("BZ"), code("DM"), code("FK"), code("GB"), code("GD"), code("GG"), code("GS"), code("IM"), code("JE"), code("KN"), code("KY"), code("LC"), code("MP"), code("MS"), code("SH"), code("TC"), code("VC"), code("VG"), code("WS") => .{ .sign = "vienna", .unit = "mph" },
        code("CA"), code("LR") => .{ .sign = "mutcd", .unit = "km/h" },
        code("GU"), code("PR"), code("US"), code("VI") => .{ .sign = "mutcd", .unit = "mph" },
        else => .{},
    };
}

fn code(country: *const [2]u8) u16 {
    return std.mem.readInt(u16, country, .big);
}

test "country codes have a three-letter form" {
    const testing = std.testing;
    var at: usize = 0;
    var previous: []const u8 = "";
    while (at < codes.len) : (at += 6) {
        const country = codes[at..][0..2];
        try testing.expect(std.mem.lessThan(u8, previous, country));
        try testing.expectEqualStrings(codes[at + 2 ..][0..3], alpha3(country).?);
        previous = country;
    }
    try testing.expectEqualStrings("DEU", alpha3("DE").?);
    try testing.expectEqual(null, alpha3("QQ"));
    try testing.expectEqual(null, alpha3(""));
}

test "speed limit signs follow the country" {
    const testing = std.testing;
    try testing.expectEqualDeep(SpeedLimit{ .sign = "mutcd", .unit = "mph" }, speedLimit("US"));
    try testing.expectEqualDeep(SpeedLimit{ .sign = "mutcd", .unit = "km/h" }, speedLimit("CA"));
    try testing.expectEqualDeep(SpeedLimit{ .sign = "vienna", .unit = "mph" }, speedLimit("GB"));
    try testing.expectEqualDeep(SpeedLimit{}, speedLimit("DE"));
    try testing.expectEqualDeep(SpeedLimit{}, speedLimit(""));
}
