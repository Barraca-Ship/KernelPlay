package main

import (
	"testing"
)

func TestGroupChannelDocumentsMultipartAndArchiveFiltering(t *testing.T) {
	docs := []RawChannelDocument{
		// Uploaded out-of-order (.002 arrives before .001 when scanning history newest-first)
		{MsgID: 102, FileName: "Xenoblade Chronicles 3.xci.002", SizeBytes: 1_500_000_000, Caption: "#Switch"},
		{MsgID: 101, FileName: "Xenoblade Chronicles 3.xci.001", SizeBytes: 2_000_000_000, Caption: "#Switch"},
		{MsgID: 103, FileName: "Metal Gear Solid (Disc 1).chd", SizeBytes: 420_000_000, TopicHeader: "Colección #PS1"},
		{MsgID: 104, FileName: "Secret Game.nsz", SizeBytes: 1_100_000_000},
		{MsgID: 105, FileName: "Mario Kart 8.zip", SizeBytes: 500_000_000},
		{MsgID: 106, FileName: "God of War.iso.rar", SizeBytes: 900_000_000},
		{MsgID: 107, FileName: "readme.txt", SizeBytes: 1024},
	}

	res := GroupChannelDocuments(docs)
	if len(res.Entries) != 2 {
		t.Fatalf("expected 2 valid grouped entries, got %d (%+v)", len(res.Entries), res.Entries)
	}
	if len(res.IgnoredFiles) != 4 {
		t.Fatalf("expected 4 ignored files (.nsz/.zip/.rar/readme.txt), got %d (%+v)", len(res.IgnoredFiles), res.IgnoredFiles)
	}

	multi := res.Entries[0]
	if multi.FileName != "Xenoblade Chronicles 3.xci" {
		t.Fatalf("unexpected merged filename: %s", multi.FileName)
	}
	if multi.ConsoleID != "switch" {
		t.Fatalf("expected switch console, got %s", multi.ConsoleID)
	}
	if multi.TotalSize != 3_500_000_000 {
		t.Fatalf("expected combined size 3500000000, got %d", multi.TotalSize)
	}
	if len(multi.Parts) != 2 || multi.Parts[0].MsgID != 101 || multi.Parts[0].OffsetStart != 0 ||
		multi.Parts[1].MsgID != 102 || multi.Parts[1].OffsetStart != 2_000_000_000 {
		t.Fatalf("unexpected multipart offsets: %+v", multi.Parts)
	}

	ps1 := res.Entries[1]
	if ps1.ConsoleID != "ps1" {
		t.Fatalf("expected ps1 from topic header #PS1, got %s", ps1.ConsoleID)
	}
}

func TestPlanVirtualRangeSlicesAcrossPartBoundary(t *testing.T) {
	parts := []VirtualPart{
		{MsgID: 10, PartNumber: 1, OffsetStart: 0, Size: 2_000_000},
		{MsgID: 11, PartNumber: 2, OffsetStart: 2_000_000, Size: 2_000_000},
		{MsgID: 12, PartNumber: 3, OffsetStart: 4_000_000, Size: 1_000_000},
	}

	// Read 4096 bytes starting 1024 bytes before the end of Part 1 -> spans Part 1 [1998976..2000000) and Part 2 [0..3072).
	slices := PlanVirtualRangeSlices(parts, 2_000_000-1024, 4096)
	if len(slices) != 2 {
		t.Fatalf("expected 2 boundary slices, got %d", len(slices))
	}
	if slices[0].Part.MsgID != 10 || slices[0].PartOffset != 1_998_976 || slices[0].Length != 1024 || slices[0].DestOffset != 0 {
		t.Fatalf("unexpected slice[0]: %+v", slices[0])
	}
	if slices[1].Part.MsgID != 11 || slices[1].PartOffset != 0 || slices[1].Length != 3072 || slices[1].DestOffset != 1024 {
		t.Fatalf("unexpected slice[1]: %+v", slices[1])
	}
}

func TestPlanAlignedFetchChunksStrict4096And512KB(t *testing.T) {
	// Arbitrary unaligned span crossing two 512 KiB windows.
	chunks := PlanAlignedFetchChunks(524_000, 2048)
	if len(chunks) != 2 {
		t.Fatalf("expected 2 aligned 512 KiB chunks, got %d", len(chunks))
	}
	for i, c := range chunks {
		if c.AlignedOffset%TelegramPartAlignBytes != 0 {
			t.Fatalf("chunk %d offset %d not 4096-aligned", i, c.AlignedOffset)
		}
		if c.FetchLimit != TelegramChunkSizeBytes || c.FetchLimit%TelegramPartAlignBytes != 0 {
			t.Fatalf("chunk %d limit %d invalid", i, c.FetchLimit)
		}
		// Must never cross a 1 MiB boundary in MTProto upload.getFile without precise flag.
		if c.AlignedOffset/(1024*1024) != (c.AlignedOffset+int64(c.FetchLimit)-1)/(1024*1024) {
			t.Fatalf("chunk %d crosses 1 MiB window: offset=%d limit=%d", i, c.AlignedOffset, c.FetchLimit)
		}
	}
	if chunks[0].SliceOffset != 524_000-0 || chunks[0].SliceLength != 524_288-524_000 {
		t.Fatalf("unexpected slice math on chunk[0]: %+v", chunks[0])
	}
	if chunks[1].AlignedOffset != 524_288 || chunks[1].SliceOffset != 0 || chunks[1].SliceLength != 2048-(524_288-524_000) {
		t.Fatalf("unexpected slice math on chunk[1]: %+v", chunks[1])
	}
}

func TestDetectConsoleHashtagPriorityAndNormalizedChannelID(t *testing.T) {
	if got := NormalizeChannelID(-1001234567890); got != 1234567890 {
		t.Fatalf("expected raw channel id 1234567890, got %d", got)
	}
	// Hashtag #PSP must override .iso default.
	if got := DetectConsoleFromMetadata("Crisis Core.iso", "Subido para #PSP", ""); got != "psp" {
		t.Fatalf("expected psp via hashtag, got %s", got)
	}
	if got := DetectConsoleFromMetadata("Metroid Prime.rvz", "", ""); got != "wii" {
		t.Fatalf("expected wii for .rvz fallback, got %s", got)
	}
	if got := DetectConsoleFromMetadata("Persona 4 Golden.iso", "", "#PS1"); got != "ps1" {
		t.Fatalf("expected ps1 via topic hashtag, got %s", got)
	}
}
