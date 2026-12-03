package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/auth"
	"github.com/gotd/td/telegram/auth/qrlogin"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

const (
	goHeapLimitBytes       = 24 * 1024 * 1024 // Strict 24 MiB ceiling for iPhone 14 Pro / 6 GB RAM + JIT
	maxConcurrentBotBlocks = 3
	idleDisconnectTimeout  = 90 * time.Second
	maxFileRefRetries      = 2
	maxBotAttemptCycles    = 2
)

func init() {
	_ = os.Setenv("GODEBUG", "asyncpreemptoff=1")
	runtime.GOMAXPROCS(2)
	debug.SetMemoryLimit(goHeapLimitBytes)
}

type managedClient struct {
	mu      sync.Mutex
	running bool
	cancel  context.CancelFunc
	client  *telegram.Client
	api     *tg.Client
	doneCh  chan struct{}
	lastUse time.Time
}

type cachedDocLocation struct {
	channelID int64
	msgID     int64
	dcID      int
	size      int64
	loc       *tg.InputDocumentFileLocation
	fetchedAt time.Time
}

type botWorker struct {
	index        int
	token        string
	isUserClient bool
	mu           sync.Mutex
	inUse        bool
	floodUntil   time.Time
	username     string
	verified     bool
	channelReady map[int64]*tg.InputChannel
	docCache     map[int64]cachedDocLocation // key: msgID
	runner       managedClient
}

type telegramTelemetry struct {
	PoolSize              int    `json:"poolSize"`
	ActiveWorkers         int    `json:"activeWorkers"`
	FloodWaitActive       bool   `json:"floodWaitActive"`
	FloodWaitRemainingSec int    `json:"floodWaitRemainingSec"`
	StatusText            string `json:"statusText"`
}

type telegramManager struct {
	mu           sync.Mutex
	apiID        int
	apiHash      string
	storage      *KeychainSessionStorage
	userRunner   managedClient
	userFallback *botWorker

	botTokens      []string
	workers        []*botWorker
	rrCursor       uint64
	globalSem      chan struct{}
	activeWorkers  atomic.Int32
	transferMux    sync.Mutex
	transferCancel context.CancelFunc

	virtualMu    sync.RWMutex
	virtualFiles map[string]VirtualTelegramFile
	virtualChan  map[string]int64

	telemetryMu           sync.Mutex
	floodWaitActive       bool
	floodWaitRemainingSec int
	statusText            string

	idleTimerOnce sync.Once
}

var globalManager = &telegramManager{
	globalSem:    make(chan struct{}, maxConcurrentBotBlocks),
	virtualFiles: make(map[string]VirtualTelegramFile),
	virtualChan:  make(map[string]int64),
}

func (m *telegramManager) initConfig(apiID int, apiHash string, storage *KeychainSessionStorage) error {
	if apiID <= 0 || strings.TrimSpace(apiHash) == "" {
		return errors.New("API ID y API Hash son obligatorios")
	}
	_ = os.Setenv("GODEBUG", "asyncpreemptoff=1")
	runtime.GOMAXPROCS(2)
	debug.SetMemoryLimit(goHeapLimitBytes)

	m.mu.Lock()
	defer m.mu.Unlock()

	if m.apiID != apiID || m.apiHash != apiHash {
		m.stopUserLocked()
		m.stopWorkersLocked()
	}
	m.apiID = apiID
	m.apiHash = strings.TrimSpace(apiHash)
	m.storage = storage
	m.userFallback = &botWorker{
		index:        -1,
		isUserClient: true,
		channelReady: make(map[int64]*tg.InputChannel),
		docCache:     make(map[int64]cachedDocLocation),
	}

	m.idleTimerOnce.Do(func() {
		go m.idleWatchdogLoop()
	})
	return nil
}

func (m *telegramManager) idleWatchdogLoop() {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for range ticker.C {
		if m.activeWorkers.Load() > 0 {
			continue
		}
		now := time.Now()
		m.mu.Lock()
		if m.userRunner.running && now.Sub(m.userRunner.lastUse) > idleDisconnectTimeout {
			m.stopUserLocked()
		}
		for _, w := range m.workers {
			w.runner.mu.Lock()
			stale := w.runner.running && !w.inUse && now.Sub(w.runner.lastUse) > idleDisconnectTimeout
			w.runner.mu.Unlock()
			if stale {
				m.stopRunner(&w.runner)
			}
		}
		m.mu.Unlock()
	}
}

func (m *telegramManager) suspendIdle() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.stopUserLocked()
	m.stopWorkersLocked()
}

func (m *telegramManager) stopUserLocked() {
	m.stopRunner(&m.userRunner)
}

func (m *telegramManager) stopWorkersLocked() {
	for _, w := range m.workers {
		m.stopRunner(&w.runner)
	}
}

func (m *telegramManager) stopRunner(r *managedClient) {
	r.mu.Lock()
	cancel := r.cancel
	done := r.doneCh
	r.running = false
	r.cancel = nil
	r.client = nil
	r.api = nil
	r.doneCh = nil
	r.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
	}
}

func (m *telegramManager) ensureUserClient(ctx context.Context) (*telegram.Client, *tg.Client, error) {
	m.mu.Lock()
	apiID := m.apiID
	apiHash := m.apiHash
	storage := m.storage
	m.mu.Unlock()

	if apiID <= 0 || apiHash == "" || storage == nil {
		return nil, nil, errors.New("puente Telegram no inicializado (faltan API ID / API Hash)")
	}

	m.userRunner.mu.Lock()
	if m.userRunner.running && m.userRunner.client != nil && m.userRunner.api != nil {
		m.userRunner.lastUse = time.Now()
		c, a := m.userRunner.client, m.userRunner.api
		m.userRunner.mu.Unlock()
		return c, a, nil
	}

	runCtx, cancel := context.WithCancel(context.Background())
	client := telegram.NewClient(apiID, apiHash, telegram.Options{
		SessionStorage: storage,
		NoUpdates:      true,
		FilePoolSize:   2,
		Device: telegram.DeviceConfig{
			DeviceModel:    "KernelPlay iOS",
			SystemVersion:  "iOS 17",
			AppVersion:     "1.0",
			SystemLangCode: "es",
			LangCode:       "es",
		},
	})
	readyCh := make(chan struct{})
	errCh := make(chan error, 1)
	doneCh := make(chan struct{})

	m.userRunner.cancel = cancel
	m.userRunner.client = client
	m.userRunner.api = client.API()
	m.userRunner.doneCh = doneCh
	m.userRunner.running = true
	m.userRunner.lastUse = time.Now()
	m.userRunner.mu.Unlock()

	go func() {
		defer close(doneCh)
		err := client.Run(runCtx, func(innerCtx context.Context) error {
			close(readyCh)
			<-innerCtx.Done()
			return nil
		})
		m.userRunner.mu.Lock()
		m.userRunner.running = false
		m.userRunner.mu.Unlock()
		if err != nil && !errors.Is(err, context.Canceled) {
			select {
			case errCh <- err:
			default:
			}
		}
	}()

	select {
	case <-readyCh:
		return client, client.API(), nil
	case err := <-errCh:
		m.stopRunner(&m.userRunner)
		return nil, nil, err
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
}

func (m *telegramManager) ensureBotWorkerClient(ctx context.Context, w *botWorker) (*telegram.Client, *tg.Client, error) {
	if w.isUserClient {
		return m.ensureUserClient(ctx)
	}

	m.mu.Lock()
	apiID := m.apiID
	apiHash := m.apiHash
	m.mu.Unlock()

	if apiID <= 0 || apiHash == "" {
		return nil, nil, errors.New("API ID / API Hash no configurados")
	}

	w.runner.mu.Lock()
	if w.runner.running && w.runner.client != nil && w.runner.api != nil {
		w.runner.lastUse = time.Now()
		c, a := w.runner.client, w.runner.api
		w.runner.mu.Unlock()
		return c, a, nil
	}

	runCtx, cancel := context.WithCancel(context.Background())
	client := telegram.NewClient(apiID, apiHash, telegram.Options{
		SessionStorage: &session.StorageMemory{},
		NoUpdates:      true,
		FilePoolSize:   1,
		Device: telegram.DeviceConfig{
			DeviceModel: "KernelPlay BotWorker",
			AppVersion:  "1.0",
		},
	})
	readyCh := make(chan struct{})
	errCh := make(chan error, 1)
	doneCh := make(chan struct{})

	w.runner.cancel = cancel
	w.runner.client = client
	w.runner.api = client.API()
	w.runner.doneCh = doneCh
	w.runner.running = true
	w.runner.lastUse = time.Now()
	w.runner.mu.Unlock()

	go func() {
		defer close(doneCh)
		err := client.Run(runCtx, func(innerCtx context.Context) error {
			status, stErr := client.Auth().Status(innerCtx)
			if stErr != nil || !status.Authorized {
				if _, botErr := client.Auth().Bot(innerCtx, w.token); botErr != nil {
					return botErr
				}
			}
			self, selfErr := client.Self(innerCtx)
			if selfErr == nil && self != nil {
				w.mu.Lock()
				w.username = self.Username
				w.verified = true
				w.mu.Unlock()
			}
			close(readyCh)
			<-innerCtx.Done()
			return nil
		})
		w.runner.mu.Lock()
		w.runner.running = false
		w.runner.mu.Unlock()
		if err != nil && !errors.Is(err, context.Canceled) {
			select {
			case errCh <- err:
			default:
			}
		}
	}()

	select {
	case <-readyCh:
		return client, client.API(), nil
	case err := <-errCh:
		m.stopRunner(&w.runner)
		return nil, nil, err
	case <-ctx.Done():
		return nil, nil, ctx.Err()
	}
}

// MARK: - Auth Flows

type authStatusResponse struct {
	Authorized  bool   `json:"authorized"`
	Username    string `json:"username,omitempty"`
	DisplayName string `json:"displayName,omitempty"`
	UserID      int64  `json:"userId,omitempty"`
	Error       string `json:"error,omitempty"`
}

func (m *telegramManager) authStatusJSON() string {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	client, _, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(authStatusResponse{Error: err.Error()})
	}
	st, err := client.Auth().Status(ctx)
	if err != nil {
		return encodeJSON(authStatusResponse{Error: err.Error()})
	}
	if !st.Authorized || st.User == nil {
		return encodeJSON(authStatusResponse{Authorized: false})
	}
	display := strings.TrimSpace(strings.TrimSpace(st.User.FirstName) + " " + strings.TrimSpace(st.User.LastName))
	return encodeJSON(authStatusResponse{
		Authorized:  true,
		Username:    st.User.Username,
		DisplayName: display,
		UserID:      st.User.ID,
	})
}

type authStepResponse struct {
	Status        string `json:"status"`
	PhoneCodeHash string `json:"phoneCodeHash,omitempty"`
	QRUrl         string `json:"qrUrl,omitempty"`
	Expires       int64  `json:"expires,omitempty"`
	Username      string `json:"username,omitempty"`
	Error         string `json:"error,omitempty"`
}

func (m *telegramManager) startPhoneAuthJSON(phone string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	client, _, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	res, err := client.Auth().SendCode(ctx, strings.TrimSpace(phone), auth.SendCodeOptions{})
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	switch v := res.(type) {
	case *tg.AuthSentCode:
		return encodeJSON(authStepResponse{
			Status:        "code_required",
			PhoneCodeHash: v.PhoneCodeHash,
		})
	case *tg.AuthSentCodeSuccess:
		return encodeJSON(authStepResponse{
			Status: "authorized",
		})
	default:
		return encodeJSON(authStepResponse{Status: "error", Error: fmt.Sprintf("respuesta SendCode inesperada: %T", res)})
	}
}

func (m *telegramManager) submitCodeJSON(phone, code, phoneCodeHash string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	client, _, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	res, err := client.Auth().SignIn(ctx, strings.TrimSpace(phone), strings.TrimSpace(code), strings.TrimSpace(phoneCodeHash))
	if errors.Is(err, auth.ErrPasswordAuthNeeded) {
		return encodeJSON(authStepResponse{Status: "2fa_required"})
	}
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	username := extractUsernameFromAuth(res)
	return encodeJSON(authStepResponse{Status: "authorized", Username: username})
}

func (m *telegramManager) submitPasswordJSON(password string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()

	client, _, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	res, err := client.Auth().Password(ctx, password)
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	return encodeJSON(authStepResponse{Status: "authorized", Username: extractUsernameFromAuth(res)})
}

func (m *telegramManager) pollQRAuthJSON() string {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	m.mu.Lock()
	apiID := m.apiID
	apiHash := m.apiHash
	m.mu.Unlock()

	client, api, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	if st, stErr := client.Auth().Status(ctx); stErr == nil && st.Authorized {
		uname := ""
		if st.User != nil {
			uname = st.User.Username
		}
		return encodeJSON(authStepResponse{Status: "authorized", Username: uname})
	}
	qr := qrlogin.NewQR(api, apiID, apiHash, qrlogin.Options{})
	res, err := qr.ExportResult(ctx)
	if err != nil {
		if tgerr.Is(err, "SESSION_PASSWORD_NEEDED") {
			return encodeJSON(authStepResponse{Status: "2fa_required"})
		}
		return encodeJSON(authStepResponse{Status: "error", Error: err.Error()})
	}
	if res.Authorization != nil {
		return encodeJSON(authStepResponse{Status: "authorized", Username: extractUsernameFromAuth(res.Authorization)})
	}
	if res.MigrateTo != nil {
		_, err := client.Auth().IfNecessary(ctx, auth.Flow{}) // fallback hint
		_ = err
		return encodeJSON(authStepResponse{Status: "error", Error: fmt.Sprintf("Requiere migrar al DC %d; usa inicio por teléfono", res.MigrateTo.DCID)})
	}
	return encodeJSON(authStepResponse{
		Status:  "qr_token",
		QRUrl:   res.Token.URL(),
		Expires: int64(res.Token.Expires().Unix()),
	})
}

func (m *telegramManager) logout() error {
	m.mu.Lock()
	storage := m.storage
	m.stopUserLocked()
	m.mu.Unlock()
	if storage != nil {
		return storage.Clear()
	}
	return nil
}

func extractUsernameFromAuth(a *tg.AuthAuthorization) string {
	if a == nil {
		return ""
	}
	if u, ok := a.User.AsNotEmpty(); ok {
		return u.Username
	}
	return ""
}

// MARK: - Channel Listing & Paginated Scanning

type channelSummary struct {
	ID       string `json:"id"`
	RawID    int64  `json:"rawId"`
	Title    string `json:"title"`
	Username string `json:"username,omitempty"`
}

type channelsResponse struct {
	Channels []channelSummary `json:"channels"`
	Error    string           `json:"error,omitempty"`
}

func (m *telegramManager) getChannelsJSON() string {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	_, api, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(channelsResponse{Channels: []channelSummary{}, Error: err.Error()})
	}

	resp, err := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{
		OffsetPeer: &tg.InputPeerEmpty{},
		Limit:      100,
	})
	if err != nil {
		return encodeJSON(channelsResponse{Channels: []channelSummary{}, Error: err.Error()})
	}
	mod, ok := resp.AsModified()
	if !ok {
		return encodeJSON(channelsResponse{Channels: []channelSummary{}})
	}

	seen := make(map[int64]struct{})
	var list []channelSummary
	for _, ch := range mod.GetChats() {
		channel, ok := ch.(*tg.Channel)
		if !ok || channel.ID == 0 {
			continue
		}
		if _, dup := seen[channel.ID]; dup {
			continue
		}
		seen[channel.ID] = struct{}{}
		botStyleID := "-100" + strconv.FormatInt(channel.ID, 10)
		list = append(list, channelSummary{
			ID:       botStyleID,
			RawID:    channel.ID,
			Title:    channel.Title,
			Username: channel.Username,
		})
	}
	return encodeJSON(channelsResponse{Channels: list})
}

type scanChannelResponse struct {
	Entries       []VirtualTelegramFile `json:"entries"`
	IgnoredFiles  []IgnoredTelegramFile `json:"ignoredFiles"`
	TotalMessages int                   `json:"totalMessages"`
	Error         string                `json:"error,omitempty"`
}

func (m *telegramManager) scanChannelJSON(channelID int64, maxMessages int) string {
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()

	_, api, err := m.ensureUserClient(ctx)
	if err != nil {
		return encodeJSON(scanChannelResponse{Entries: []VirtualTelegramFile{}, Error: err.Error()})
	}

	rawChannelID := NormalizeChannelID(channelID)
	inChan, err := resolveInputChannel(ctx, api, rawChannelID)
	if err != nil {
		return encodeJSON(scanChannelResponse{Entries: []VirtualTelegramFile{}, Error: err.Error()})
	}

	if maxMessages <= 0 {
		maxMessages = 2000
	}

	type rawMsgRecord struct {
		msg         *tg.Message
		doc         *tg.Document
		fileName    string
		replyToID   int
		replyTopID  int
	}

	msgTexts := make(map[int]string)
	var records []rawMsgRecord
	offsetID := 0
	totalScanned := 0

	for totalScanned < maxMessages {
		batchLimit := 100
		if rem := maxMessages - totalScanned; rem < batchLimit {
			batchLimit = rem
		}
		res, err := api.MessagesGetHistory(ctx, &tg.MessagesGetHistoryRequest{
			Peer: &tg.InputPeerChannel{
				ChannelID:  inChan.ChannelID,
				AccessHash: inChan.AccessHash,
			},
			OffsetID: offsetID,
			Limit:    batchLimit,
		})
		if err != nil {
			return encodeJSON(scanChannelResponse{Entries: []VirtualTelegramFile{}, Error: err.Error()})
		}
		mod, ok := res.AsModified()
		if !ok {
			break
		}
		msgs := mod.GetMessages()
		if len(msgs) == 0 {
			break
		}

		minBatchID := offsetID
		for _, item := range msgs {
			totalScanned++
			switch msg := item.(type) {
			case *tg.MessageService:
				if minBatchID == 0 || msg.ID < minBatchID {
					minBatchID = msg.ID
				}
				if tc, ok := msg.Action.(*tg.MessageActionTopicCreate); ok && strings.TrimSpace(tc.Title) != "" {
					msgTexts[msg.ID] = tc.Title
				}
			case *tg.Message:
				if minBatchID == 0 || msg.ID < minBatchID {
					minBatchID = msg.ID
				}
				if strings.TrimSpace(msg.Message) != "" {
					msgTexts[msg.ID] = msg.Message
				}
				mediaDoc, ok := msg.Media.(*tg.MessageMediaDocument)
				if !ok {
					continue
				}
				doc, ok := mediaDoc.Document.(*tg.Document)
				if !ok || doc.Size <= 0 {
					continue
				}
				fileName := ""
				for _, attr := range doc.Attributes {
					if fn, ok := attr.(*tg.DocumentAttributeFilename); ok {
						fileName = fn.FileName
						break
					}
				}
				if fileName == "" {
					fileName = "msg_" + strconv.Itoa(msg.ID)
				}
				rec := rawMsgRecord{
					msg:      msg,
					doc:      doc,
					fileName: fileName,
				}
				if rh, ok := msg.ReplyTo.(*tg.MessageReplyHeader); ok {
					rec.replyToID = rh.ReplyToMsgID
					rec.replyTopID = rh.ReplyToTopID
				}
				records = append(records, rec)
			}
		}

		if len(msgs) < batchLimit || minBatchID <= 1 || minBatchID == offsetID {
			break
		}
		offsetID = minBatchID
	}

	rawDocs := make([]RawChannelDocument, 0, len(records))
	for _, r := range records {
		topic := ""
		if r.replyTopID > 0 {
			topic = msgTexts[r.replyTopID]
		}
		if topic == "" && r.replyToID > 0 {
			topic = msgTexts[r.replyToID]
		}
		rawDocs = append(rawDocs, RawChannelDocument{
			MsgID:       int64(r.msg.ID),
			FileName:    r.fileName,
			SizeBytes:   r.doc.Size,
			MimeType:    r.doc.MimeType,
			Caption:     r.msg.Message,
			TopicHeader: topic,
		})
	}

	grouped := GroupChannelDocuments(rawDocs)

	m.virtualMu.Lock()
	for _, entry := range grouped.Entries {
		m.virtualFiles[entry.VirtualID] = entry
		m.virtualChan[entry.VirtualID] = rawChannelID
	}
	m.virtualMu.Unlock()

	return encodeJSON(scanChannelResponse{
		Entries:       grouped.Entries,
		IgnoredFiles:  grouped.IgnoredFiles,
		TotalMessages: totalScanned,
	})
}

func resolveInputChannel(ctx context.Context, api *tg.Client, rawChannelID int64) (*tg.InputChannel, error) {
	// Fast path: ask Telegram directly (works when user/bot is participant or admin).
	resp, err := api.ChannelsGetChannels(ctx, []tg.InputChannelClass{&tg.InputChannel{ChannelID: rawChannelID}})
	if err == nil {
		for _, ch := range resp.GetChats() {
			if channel, ok := ch.(*tg.Channel); ok && channel.ID == rawChannelID {
				return channel.AsInput(), nil
			}
		}
	}
	// Secondary lookup through user's recent dialogs in case AccessHash wasn't pre-populated.
	dialogs, dErr := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{
		OffsetPeer: &tg.InputPeerEmpty{},
		Limit:      100,
	})
	if dErr == nil {
		if mod, ok := dialogs.AsModified(); ok {
			for _, ch := range mod.GetChats() {
				if channel, ok := ch.(*tg.Channel); ok && channel.ID == rawChannelID {
					return channel.AsInput(), nil
				}
			}
		}
	}
	if err != nil {
		return nil, fmt.Errorf("no se pudo resolver el canal %d: %w", rawChannelID, err)
	}
	return nil, fmt.Errorf("canal %d no accesible", rawChannelID)
}

func (m *telegramManager) registerVirtualFile(virtualID string, channelID int64, partsJSON string) error {
	var parts []VirtualPart
	if err := json.Unmarshal([]byte(partsJSON), &parts); err != nil {
		return err
	}
	var total int64
	for i := range parts {
		if parts[i].OffsetStart == 0 && i > 0 {
			parts[i].OffsetStart = total
		}
		total += parts[i].Size
	}
	m.virtualMu.Lock()
	m.virtualFiles[virtualID] = VirtualTelegramFile{
		VirtualID: virtualID,
		TotalSize: total,
		Parts:     parts,
	}
	m.virtualChan[virtualID] = NormalizeChannelID(channelID)
	m.virtualMu.Unlock()
	return nil
}

// MARK: - Bot Pool Configuration, Verification & Aligned Range Downloads

type botCheckItem struct {
	Index    int    `json:"index"`
	Username string `json:"username,omitempty"`
	Valid    bool   `json:"valid"`
	Error    string `json:"error,omitempty"`
}

type botVerifyResponse struct {
	Total int            `json:"total"`
	Valid int            `json:"valid"`
	Bots  []botCheckItem `json:"bots"`
	Error string         `json:"error,omitempty"`
}

func (m *telegramManager) configureBots(tokens []string) {
	cleaned := deduplicateTokens(tokens)
	m.mu.Lock()
	defer m.mu.Unlock()

	if len(cleaned) == len(m.botTokens) {
		same := true
		for i := range cleaned {
			if cleaned[i] != m.botTokens[i] {
				same = false
				break
			}
		}
		if same {
			return
		}
	}

	m.stopWorkersLocked()
	m.botTokens = cleaned
	workers := make([]*botWorker, len(cleaned))
	for i, tok := range cleaned {
		workers[i] = &botWorker{
			index:        i,
			token:        tok,
			channelReady: make(map[int64]*tg.InputChannel),
			docCache:     make(map[int64]cachedDocLocation),
		}
	}
	m.workers = workers
}

func (m *telegramManager) verifyBotsJSON(channelID int64, tokens []string) string {
	cleaned := deduplicateTokens(tokens)
	m.configureBots(cleaned)

	rawChannelID := NormalizeChannelID(channelID)
	results := make([]botCheckItem, len(cleaned))
	validCount := 0

	var wg sync.WaitGroup
	var resMu sync.Mutex
	for i := range m.workers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			w := m.workers[idx]
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()

			_, api, err := m.ensureBotWorkerClient(ctx, w)
			item := botCheckItem{Index: idx}
			if err != nil {
				item.Error = err.Error()
			} else if rawChannelID > 0 {
				inChan, chErr := resolveInputChannel(ctx, api, rawChannelID)
				if chErr != nil {
					item.Username = w.username
					item.Error = "Bot sin acceso al canal: " + chErr.Error()
				} else {
					w.mu.Lock()
					w.channelReady[rawChannelID] = inChan
					item.Username = w.username
					w.mu.Unlock()
					item.Valid = true
				}
			} else {
				w.mu.Lock()
				item.Username = w.username
				w.mu.Unlock()
				item.Valid = true
			}

			resMu.Lock()
			results[idx] = item
			if item.Valid {
				validCount++
			}
			resMu.Unlock()
		}(i)
	}
	wg.Wait()

	return encodeJSON(botVerifyResponse{
		Total: len(cleaned),
		Valid: validCount,
		Bots:  results,
	})
}

func deduplicateTokens(tokens []string) []string {
	seen := make(map[string]struct{}, len(tokens))
	var out []string
	for _, raw := range tokens {
		tok := strings.TrimSpace(raw)
		if tok == "" {
			continue
		}
		if _, exists := seen[tok]; exists {
			continue
		}
		seen[tok] = struct{}{}
		out = append(out, tok)
	}
	return out
}

func (m *telegramManager) cancelAll() {
	m.transferMux.Lock()
	cancel := m.transferCancel
	m.transferCancel = nil
	m.transferMux.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (m *telegramManager) readRange(virtualID string, offset, length int64, dst []byte) (int64, int, string) {
	if offset < 0 || length < 0 || int64(len(dst)) < length {
		return 0, http.StatusRequestedRangeNotSatisfiable, "Rango inválido o buffer insuficiente"
	}
	if length == 0 {
		return 0, http.StatusPartialContent, ""
	}

	m.virtualMu.RLock()
	vfile, exists := m.virtualFiles[virtualID]
	channelID := m.virtualChan[virtualID]
	m.virtualMu.RUnlock()
	if !exists || len(vfile.Parts) == 0 || channelID <= 0 {
		return 0, http.StatusNotFound, "Archivo virtual Telegram no registrado"
	}
	if offset >= vfile.TotalSize {
		return 0, http.StatusRequestedRangeNotSatisfiable, "Lectura fuera de rango"
	}
	clampedLen := length
	if offset+clampedLen > vfile.TotalSize {
		clampedLen = vfile.TotalSize - offset
	}

	slices := PlanVirtualRangeSlices(vfile.Parts, offset, clampedLen)
	if len(slices) == 0 {
		return 0, http.StatusRequestedRangeNotSatisfiable, "Sin partes válidas para el rango solicitado"
	}

	reqCtx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	m.transferMux.Lock()
	prevCancel := m.transferCancel
	parentCtx, parentCancel := context.WithCancel(context.Background())
	m.transferCancel = parentCancel
	_ = prevCancel
	m.transferMux.Unlock()

	go func() {
		select {
		case <-parentCtx.Done():
			cancel()
		case <-reqCtx.Done():
		}
	}()

	var totalCopied int64
	for _, sl := range slices {
		chunks := PlanAlignedFetchChunks(sl.PartOffset, sl.Length)
		var partCopied int64
		for _, ch := range chunks {
			rawChunk, httpStatus, errText := m.fetchChunkWithPool(reqCtx, channelID, sl.Part.MsgID, ch.AlignedOffset, ch.FetchLimit)
			if errText != "" {
				return 0, httpStatus, errText
			}
			if len(rawChunk) <= ch.SliceOffset {
				break
			}
			avail := rawChunk[ch.SliceOffset:]
			take := ch.SliceLength
			if len(avail) < take {
				take = len(avail)
			}
			targetStart := sl.DestOffset + partCopied
			copy(dst[targetStart:targetStart+int64(take)], avail[:take])
			partCopied += int64(take)
			totalCopied += int64(take)
		}
	}

	return totalCopied, http.StatusPartialContent, ""
}

func (m *telegramManager) acquireWorker(ctx context.Context) (*botWorker, int, string) {
	// Bound total concurrent MTProto block downloads to protect 6 GB RAM + JIT threads.
	select {
	case m.globalSem <- struct{}{}:
	case <-ctx.Done():
		return nil, http.StatusServiceUnavailable, "Descarga Telegram cancelada"
	}

	m.mu.Lock()
	workers := m.workers
	fallback := m.userFallback
	m.mu.Unlock()

	candidates := workers
	if len(candidates) == 0 {
		candidates = []*botWorker{fallback}
	}

	for cycle := 0; cycle < 40; cycle++ {
		now := time.Now()
		var soonestFlood time.Time
		startIdx := int(atomic.AddUint64(&m.rrCursor, 1)) % len(candidates)

		for i := 0; i < len(candidates); i++ {
			w := candidates[(startIdx+i)%len(candidates)]
			w.mu.Lock()
			busy := w.inUse
			floodUntil := w.floodUntil
			if !busy && now.After(floodUntil) {
				w.inUse = true
				w.mu.Unlock()
				m.activeWorkers.Add(1)
				return w, 0, ""
			}
			if floodUntil.After(now) && (soonestFlood.IsZero() || floodUntil.Before(soonestFlood)) {
				soonestFlood = floodUntil
			}
			w.mu.Unlock()
		}

		waitDur := 60 * time.Millisecond
		if !soonestFlood.IsZero() && soonestFlood.After(now) {
			rem := time.Until(soonestFlood)
			if rem > 15*time.Second {
				<-m.globalSem
				sec := int(rem.Seconds()) + 1
				m.setFloodStatus(true, sec, fmt.Sprintf("Telegram FloodWait (%ds)", sec))
				return nil, http.StatusTooManyRequests, fmt.Sprintf("Telegram FloodWait (%ds)", sec)
			}
			sec := int(rem.Seconds()) + 1
			m.setFloodStatus(true, sec, fmt.Sprintf("Telegram FloodWait (%ds): rotando bots…", sec))
			if rem < 750*time.Millisecond {
				waitDur = rem + 15*time.Millisecond
			} else {
				waitDur = 500 * time.Millisecond
			}
		}

		select {
		case <-time.After(waitDur):
		case <-ctx.Done():
			<-m.globalSem
			return nil, http.StatusServiceUnavailable, "Descarga Telegram cancelada"
		}
	}

	<-m.globalSem
	return nil, http.StatusServiceUnavailable, "Pool de bots ocupado"
}

func (m *telegramManager) releaseWorker(w *botWorker) {
	if w != nil {
		w.mu.Lock()
		w.inUse = false
		w.mu.Unlock()
		m.activeWorkers.Add(-1)
	}
	<-m.globalSem
}

func (m *telegramManager) setFloodStatus(active bool, remainingSec int, statusText string) {
	m.telemetryMu.Lock()
	m.floodWaitActive = active
	m.floodWaitRemainingSec = remainingSec
	m.statusText = statusText
	m.telemetryMu.Unlock()
}

func (m *telegramManager) fetchChunkWithPool(ctx context.Context, channelID, msgID, alignedOffset int64, limit int) ([]byte, int, string) {
	var lastErr error
	for attempt := 0; attempt < maxBotAttemptCycles*2; attempt++ {
		w, acqCode, acqErr := m.acquireWorker(ctx)
		if w == nil {
			return nil, acqCode, acqErr
		}

		data, err := m.fetchSingleChunkViaWorker(ctx, w, channelID, msgID, alignedOffset, limit)
		m.releaseWorker(w)

		if err == nil {
			m.setFloodStatus(false, 0, "")
			return data, http.StatusPartialContent, ""
		}
		lastErr = err

		if waitDur, isFlood := tgerr.AsFloodWait(err); isFlood {
			w.mu.Lock()
			w.floodUntil = time.Now().Add(waitDur + time.Second)
			w.mu.Unlock()
			sec := int(waitDur.Seconds()) + 1
			m.setFloodStatus(true, sec, fmt.Sprintf("FloodWait %ds en bot #%d: cambiando de bot…", sec, w.index+1))
			continue
		}

		if auth.IsUnauthorized(err) {
			return nil, http.StatusUnauthorized, "Sesión o token de bot sin autorización: " + err.Error()
		}
		if errors.Is(err, context.Canceled) {
			return nil, http.StatusServiceUnavailable, "Cancelado"
		}
		// Retry transient network errors on next worker.
	}

	if lastErr != nil {
		return nil, http.StatusServiceUnavailable, "Error MTProto: " + lastErr.Error()
	}
	return nil, http.StatusServiceUnavailable, "Error desconocido en transferencia MTProto"
}

func (m *telegramManager) fetchSingleChunkViaWorker(
	ctx context.Context,
	w *botWorker,
	channelID, msgID, alignedOffset int64,
	limit int,
) ([]byte, error) {
	client, api, err := m.ensureBotWorkerClient(ctx, w)
	if err != nil {
		return nil, err
	}

	for refTry := 0; refTry <= maxFileRefRetries; refTry++ {
		meta, err := m.workerDocMeta(ctx, w, api, channelID, msgID, refTry > 0)
		if err != nil {
			return nil, err
		}

		inv, invErr := client.FileDC(ctx, meta.dcID)
		fileAPI := api
		if invErr == nil && inv != nil {
			fileAPI = tg.NewClient(inv)
		}

		res, err := fileAPI.UploadGetFile(ctx, &tg.UploadGetFileRequest{
			Location: meta.loc,
			Offset:   alignedOffset,
			Limit:    limit,
		})
		if err != nil {
			if isFileRefError(err) && refTry < maxFileRefRetries {
				continue
			}
			return nil, err
		}

		switch out := res.(type) {
		case *tg.UploadFile:
			return out.Bytes, nil
		default:
			return nil, fmt.Errorf("respuesta UploadGetFile inesperada %T", res)
		}
	}
	return nil, errors.New("FILE_REFERENCE_EXPIRED tras reintentar")
}

func (m *telegramManager) workerDocMeta(
	ctx context.Context,
	w *botWorker,
	api *tg.Client,
	channelID, msgID int64,
	forceRefresh bool,
) (cachedDocLocation, error) {
	if !forceRefresh {
		w.mu.Lock()
		cached, ok := w.docCache[msgID]
		w.mu.Unlock()
		if ok && cached.channelID == channelID && time.Since(cached.fetchedAt) < 15*time.Minute {
			return cached, nil
		}
	}

	w.mu.Lock()
	inChan := w.channelReady[channelID]
	w.mu.Unlock()
	if inChan == nil {
		resolved, err := resolveInputChannel(ctx, api, channelID)
		if err != nil {
			return cachedDocLocation{}, err
		}
		inChan = resolved
		w.mu.Lock()
		w.channelReady[channelID] = inChan
		w.mu.Unlock()
	}

	resp, err := api.ChannelsGetMessages(ctx, &tg.ChannelsGetMessagesRequest{
		Channel: inChan,
		ID:      []tg.InputMessageClass{&tg.InputMessageID{ID: int(msgID)}},
	})
	if err != nil {
		return cachedDocLocation{}, err
	}
	mod, ok := resp.AsModified()
	if !ok || len(mod.GetMessages()) == 0 {
		return cachedDocLocation{}, fmt.Errorf("mensaje %d no encontrado", msgID)
	}
	msg, ok := mod.GetMessages()[0].(*tg.Message)
	if !ok {
		return cachedDocLocation{}, fmt.Errorf("mensaje %d vacío o inaccesible", msgID)
	}
	media, ok := msg.Media.(*tg.MessageMediaDocument)
	if !ok {
		return cachedDocLocation{}, fmt.Errorf("mensaje %d no contiene documento", msgID)
	}
	doc, ok := media.Document.(*tg.Document)
	if !ok {
		return cachedDocLocation{}, fmt.Errorf("documento inválido en mensaje %d", msgID)
	}

	meta := cachedDocLocation{
		channelID: channelID,
		msgID:     msgID,
		dcID:      doc.DCID,
		size:      doc.Size,
		loc:       doc.AsInputDocumentFileLocation(""),
		fetchedAt: time.Now(),
	}
	w.mu.Lock()
	w.docCache[msgID] = meta
	w.mu.Unlock()
	return meta, nil
}

func isFileRefError(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "FILE_REFERENCE_") ||
		tgerr.Is(err, "FILE_REFERENCE_EXPIRED") ||
		tgerr.Is(err, "FILE_REFERENCE_INVALID") ||
		tgerr.Is(err, "FILE_REFERENCE_EMPTY")
}

func (m *telegramManager) getTelemetryJSON() string {
	m.mu.Lock()
	poolSize := len(m.workers)
	m.mu.Unlock()

	m.telemetryMu.Lock()
	floodActive := m.floodWaitActive
	floodSec := m.floodWaitRemainingSec
	status := m.statusText
	m.telemetryMu.Unlock()

	return encodeJSON(telegramTelemetry{
		PoolSize:              poolSize,
		ActiveWorkers:         int(m.activeWorkers.Load()),
		FloodWaitActive:       floodActive,
		FloodWaitRemainingSec: floodSec,
		StatusText:            status,
	})
}

func encodeJSON(v any) string {
	b, err := json.Marshal(v)
	if err != nil {
		return fmt.Sprintf(`{"error":%q}`, err.Error())
	}
	return string(b)
}

var _ io.Closer = (* telegramIdleNoopCloser)(nil)

type telegramIdleNoopCloser struct{}

func (telegramIdleNoopCloser) Close() error { return nil }

var _ = rand.Reader
