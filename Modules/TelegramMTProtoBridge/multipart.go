package main

import (
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

const (
	// Aligned chunk size for MTProto upload.getFile without Precise flag:
	// 512 KiB is a multiple of 4096 B, evenly divides 1 MiB, and stays inside every 1 MiB window.
	TelegramPartAlignBytes = 4096
	TelegramChunkSizeBytes = 512 * 1024
)

type RawChannelDocument struct {
	MsgID       int64  `json:"msgId"`
	FileName    string `json:"fileName"`
	SizeBytes   int64  `json:"sizeBytes"`
	MimeType    string `json:"mimeType,omitempty"`
	Caption     string `json:"caption,omitempty"`
	TopicHeader string `json:"topicHeader,omitempty"`
}

type VirtualPart struct {
	MsgID       int64 `json:"msgId"`
	PartNumber  int   `json:"partNumber"`
	OffsetStart int64 `json:"offsetStart"`
	Size        int64 `json:"size"`
}

type VirtualTelegramFile struct {
	VirtualID   string        `json:"virtualId"`
	DisplayName string        `json:"displayName"`
	FileName    string        `json:"fileName"`
	ConsoleID   string        `json:"consoleId"`
	TotalSize   int64         `json:"totalSize"`
	Caption     string        `json:"caption,omitempty"`
	TopicHeader string        `json:"topicHeader,omitempty"`
	Parts       []VirtualPart `json:"parts"`
}

type IgnoredTelegramFile struct {
	MsgID    int64  `json:"msgId"`
	FileName string `json:"fileName"`
	Reason   string `json:"reason"`
}

type ScanGroupingResult struct {
	Entries      []VirtualTelegramFile `json:"entries"`
	IgnoredFiles []IgnoredTelegramFile `json:"ignoredFiles"`
}

type PartReadSlice struct {
	Part       VirtualPart
	PartOffset int64
	Length     int64
	DestOffset int64
}

type AlignedFetchChunk struct {
	AlignedOffset int64
	FetchLimit    int
	SliceOffset   int
	SliceLength   int
}

var (
	multipartNumericSuffixRe = regexp.MustCompile(`(?i)^(.+)\.(\d{3,4})$`)
	multipartPartSuffixRe    = regexp.MustCompile(`(?i)^(.+?)(?:[._-])?part(\d{1,3})(\.[a-z0-9]+)$`)
	multipartTrailingPartRe  = regexp.MustCompile(`(?i)^(.+)\.part(\d{1,3})$`)
	hashtagPatternRe         = regexp.MustCompile(`(?i)#([a-z0-9_+-]+)`)
)

// NormalizeChannelID converts Bot-API supergroup/channel IDs (`-1001234567890`) to MTProto channel IDs (`1234567890`).
func NormalizeChannelID(id int64) int64 {
	if id <= -1000000000000 {
		return (-id) - 1000000000000
	}
	if id < 0 {
		return -id
	}
	return id
}

// ParseSplitPart extracts base ROM filename and 1-based part number if the file is part of a split upload.
// Supports `<name>.<ext>.001`, `<name>.<ext>.part1`, and `<name>.part1.<ext>`.
func ParseSplitPart(fileName string) (baseName string, partNumber int, isSplit bool) {
	trimmed := strings.TrimSpace(fileName)
	if trimmed == "" {
		return "", 0, false
	}
	if m := multipartNumericSuffixRe.FindStringSubmatch(trimmed); len(m) == 3 {
		n, err := strconv.Atoi(m[2])
		if err == nil && n >= 1 {
			return m[1], n, true
		}
	}
	if m := multipartTrailingPartRe.FindStringSubmatch(trimmed); len(m) == 3 {
		n, err := strconv.Atoi(m[2])
		if err == nil && n >= 1 {
			return m[1], n, true
		}
	}
	if m := multipartPartSuffixRe.FindStringSubmatch(trimmed); len(m) == 4 {
		n, err := strconv.Atoi(m[2])
		if err == nil && n >= 1 {
			return m[1] + m[3], n, true
		}
	}
	return trimmed, 0, false
}

// IsBlockedCompressedArchive checks whether the effective ROM filename is an unsupported solid/compressed archive.
func IsBlockedCompressedArchive(fileName string) (string, bool) {
	base, _, _ := ParseSplitPart(fileName)
	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(base)))
	switch ext {
	case ".zip", ".rar", ".7z", ".nsz", ".xcz":
		return "Archivo comprimido (" + ext + ") no soportado para streaming directo", true
	default:
		return "", false
	}
}

// DetectConsoleFromMetadata resolves console ID giving priority to explicit hashtags (`#GBA`, `#PS1`, etc.),
// then falling back to the unsplit ROM extension (`.chd`, `.iso`, `.zcci`, `.rvz`, `.xci`, etc.).
func DetectConsoleFromMetadata(fileName, caption, topicHeader string) string {
	combinedTags := caption + " " + topicHeader
	for _, match := range hashtagPatternRe.FindAllStringSubmatch(combinedTags, -1) {
		if len(match) < 2 {
			continue
		}
		if consoleID, ok := mapHashtagToConsoleID(match[1]); ok {
			return consoleID
		}
	}

	base, _, _ := ParseSplitPart(fileName)
	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(base)))
	switch ext {
	case ".gba", ".agb":
		return "gba"
	case ".sfc", ".smc":
		return "snes"
	case ".nds", ".dsi":
		return "nds"
	case ".pbp", ".m3u":
		return "ps1"
	case ".cso":
		return "psp"
	case ".3ds", ".cci", ".cxi", ".zcci", ".z3ds":
		return "3ds"
	case ".gcm", ".ciso", ".gcz", ".dol":
		return "gamecube"
	case ".wbfs", ".wia", ".rvz", ".wad":
		return "wii"
	case ".xci", ".nsp", ".nro":
		return "switch"
	case ".chd":
		lower := strings.ToLower(base + " " + combinedTags)
		if strings.Contains(lower, "psp") {
			return "psp"
		}
		return "ps1"
	case ".iso":
		lower := strings.ToLower(base + " " + combinedTags)
		switch {
		case strings.Contains(lower, "wii"):
			return "wii"
		case strings.Contains(lower, "gamecube") || strings.Contains(lower, "gc"):
			return "gamecube"
		case strings.Contains(lower, "ps1") || strings.Contains(lower, "psx"):
			return "ps1"
		default:
			return "psp"
		}
	default:
		return ""
	}
}

func mapHashtagToConsoleID(tag string) (string, bool) {
	switch strings.ToLower(strings.TrimSpace(tag)) {
	case "gba", "gameboyadvance":
		return "gba", true
	case "snes", "supernintendo", "sfc":
		return "snes", true
	case "nds", "ds", "nintendods":
		return "nds", true
	case "ps1", "psx", "playstation":
		return "ps1", true
	case "psp", "playstationportable":
		return "psp", true
	case "3ds", "threeds", "nintendo3ds", "azahar":
		return "3ds", true
	case "gc", "ngc", "gamecube":
		return "gamecube", true
	case "wii", "nintendowii":
		return "wii", true
	case "switch", "nsw", "nintendoswitch", "nx":
		return "switch", true
	default:
		return "", false
	}
}

// GroupChannelDocuments combines split multipart uploads (`.001`, `.002`, ...) into single virtual ROM files,
// filters blocked compressed formats (`.zip`, `.rar`, `.7z`, `.nsz`, `.xcz`), and skips non-ROM documents.
func GroupChannelDocuments(docs []RawChannelDocument) ScanGroupingResult {
	type pendingPart struct {
		doc        RawChannelDocument
		partNumber int
		isSplit    bool
	}
	type groupAccumulator struct {
		baseName string
		parts    []pendingPart
	}

	order := make([]string, 0, len(docs))
	groups := make(map[string]*groupAccumulator, len(docs))
	var ignored []IgnoredTelegramFile

	for _, doc := range docs {
		name := strings.TrimSpace(doc.FileName)
		if name == "" || doc.SizeBytes <= 0 {
			continue
		}
		if reason, blocked := IsBlockedCompressedArchive(name); blocked {
			ignored = append(ignored, IgnoredTelegramFile{
				MsgID:    doc.MsgID,
				FileName: name,
				Reason:   reason,
			})
			continue
		}
		baseName, partNum, isSplit := ParseSplitPart(name)
		consoleID := DetectConsoleFromMetadata(baseName, doc.Caption, doc.TopicHeader)
		if consoleID == "" {
			// Skip unrelated non-ROM files (images, text guides, etc.) without failing the scan.
			ignored = append(ignored, IgnoredTelegramFile{
				MsgID:    doc.MsgID,
				FileName: name,
				Reason:   "Extensión no reconocida como ROM compatible",
			})
			continue
		}

		groupKey := strings.ToLower(baseName)
		if !isSplit {
			// Keep standalone files distinct even if uploaded twice.
			groupKey = groupKey + "#" + strconv.FormatInt(doc.MsgID, 10)
		}
		acc, exists := groups[groupKey]
		if !exists {
			acc = &groupAccumulator{baseName: baseName}
			groups[groupKey] = acc
			order = append(order, groupKey)
		}
		acc.parts = append(acc.parts, pendingPart{
			doc:        doc,
			partNumber: partNum,
			isSplit:    isSplit,
		})
	}

	entries := make([]VirtualTelegramFile, 0, len(order))
	for _, key := range order {
		acc := groups[key]
		sort.SliceStable(acc.parts, func(i, j int) bool {
			if acc.parts[i].partNumber != acc.parts[j].partNumber {
				return acc.parts[i].partNumber < acc.parts[j].partNumber
			}
			return acc.parts[i].doc.MsgID < acc.parts[j].doc.MsgID
		})

		// Validate contiguous part indices for split files so corrupted partial uploads are surfaced cleanly.
		if acc.parts[0].isSplit && acc.parts[0].partNumber != 1 {
			ignored = append(ignored, IgnoredTelegramFile{
				MsgID:    acc.parts[0].doc.MsgID,
				FileName: acc.baseName,
				Reason:   "Falta la parte .001 inicial del archivo dividido",
			})
			continue
		}

		var totalSize int64
		var caption string
		var topicHeader string
		parts := make([]VirtualPart, 0, len(acc.parts))
		for idx, p := range acc.parts {
			if p.isSplit && idx > 0 && p.partNumber != acc.parts[idx-1].partNumber+1 {
				// Missing intermediate part; mark as ignored.
				totalSize = -1
				ignored = append(ignored, IgnoredTelegramFile{
					MsgID:    p.doc.MsgID,
					FileName: acc.baseName,
					Reason:   "Archivo dividido incompleto (falta parte intermedia)",
				})
				break
			}
			parts = append(parts, VirtualPart{
				MsgID:       p.doc.MsgID,
				PartNumber:  p.partNumber,
				OffsetStart: totalSize,
				Size:        p.doc.SizeBytes,
			})
			totalSize += p.doc.SizeBytes
			if caption == "" && strings.TrimSpace(p.doc.Caption) != "" {
				caption = strings.TrimSpace(p.doc.Caption)
			}
			if topicHeader == "" && strings.TrimSpace(p.doc.TopicHeader) != "" {
				topicHeader = strings.TrimSpace(p.doc.TopicHeader)
			}
		}
		if totalSize <= 0 || len(parts) == 0 {
			continue
		}

		consoleID := DetectConsoleFromMetadata(acc.baseName, caption, topicHeader)
		virtualID := "tgv_" + strconv.FormatInt(parts[0].MsgID, 10)
		displayName := strings.TrimSuffix(acc.baseName, filepath.Ext(acc.baseName))

		entries = append(entries, VirtualTelegramFile{
			VirtualID:   virtualID,
			DisplayName: displayName,
			FileName:    acc.baseName,
			ConsoleID:   consoleID,
			TotalSize:   totalSize,
			Caption:     caption,
			TopicHeader: topicHeader,
			Parts:       parts,
		})
	}

	return ScanGroupingResult{
		Entries:      entries,
		IgnoredFiles: ignored,
	}
}

// PlanVirtualRangeSlices maps a global `[offset, offset+length)` read onto individual Telegram part segments.
func PlanVirtualRangeSlices(parts []VirtualPart, offset, length int64) []PartReadSlice {
	if offset < 0 || length <= 0 || len(parts) == 0 {
		return nil
	}
	reqEnd := offset + length
	var slices []PartReadSlice
	var destOffset int64

	for _, part := range parts {
		partEnd := part.OffsetStart + part.Size
		if partEnd <= offset || part.OffsetStart >= reqEnd {
			continue
		}
		overlapStart := offset
		if part.OffsetStart > overlapStart {
			overlapStart = part.OffsetStart
		}
		overlapEnd := reqEnd
		if partEnd < overlapEnd {
			overlapEnd = partEnd
		}
		sliceLen := overlapEnd - overlapStart
		if sliceLen <= 0 {
			continue
		}
		slices = append(slices, PartReadSlice{
			Part:       part,
			PartOffset: overlapStart - part.OffsetStart,
			Length:     sliceLen,
			DestOffset: destOffset,
		})
		destOffset += sliceLen
	}
	return slices
}

// PlanAlignedFetchChunks breaks a part-relative `[partOffset, partOffset+length)` span into
// strict `4096 B` aligned, `512 KiB` bounded MTProto `upload.getFile` requests that never cross a 1 MiB window.
func PlanAlignedFetchChunks(partOffset, length int64) []AlignedFetchChunk {
	if partOffset < 0 || length <= 0 {
		return nil
	}
	const chunk = int64(TelegramChunkSizeBytes) // 512 KiB
	end := partOffset + length
	firstChunkStart := (partOffset / chunk) * chunk
	var plan []AlignedFetchChunk

	for aligned := firstChunkStart; aligned < end; aligned += chunk {
		chunkEnd := aligned + chunk
		wantStart := partOffset
		if aligned > wantStart {
			wantStart = aligned
		}
		wantEnd := end
		if chunkEnd < wantEnd {
			wantEnd = chunkEnd
		}
		plan = append(plan, AlignedFetchChunk{
			AlignedOffset: aligned,
			FetchLimit:    TelegramChunkSizeBytes,
			SliceOffset:   int(wantStart - aligned),
			SliceLength:   int(wantEnd - wantStart),
		})
	}
	return plan
}
