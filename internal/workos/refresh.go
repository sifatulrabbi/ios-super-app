package workos

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
)

var ErrRefreshRejected = errors.New("refresh rejected")
var ErrRefreshUnavailable = errors.New("refresh unavailable")

type Tokens struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
}

type Refresher struct {
	client   *http.Client
	url      string
	clientID string
	apiKey   string
}

func NewRefresher(clientID, apiKey string) (*Refresher, error) {
	if clientID == "" || apiKey == "" {
		return nil, errors.New("missing WorkOS refresh configuration")
	}
	return &Refresher{client: &http.Client{Timeout: 10 * time.Second}, url: "https://api.workos.com/user_management/authenticate", clientID: clientID, apiKey: apiKey}, nil
}

func (r *Refresher) Refresh(ctx context.Context, token string) (Tokens, error) {
	if token == "" || len(token) > 4096 || strings.TrimSpace(token) != token {
		return Tokens{}, ErrRefreshRejected
	}
	body, err := json.Marshal(map[string]string{"grant_type": "refresh_token", "client_id": r.clientID, "client_secret": r.apiKey, "refresh_token": token})
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, r.url, bytes.NewReader(body))
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := r.client.Do(request)
	if err != nil {
		return Tokens{}, ErrRefreshUnavailable
	}
	defer response.Body.Close()
	if response.StatusCode == http.StatusBadRequest || response.StatusCode == http.StatusUnauthorized || response.StatusCode == http.StatusForbidden {
		return Tokens{}, ErrRefreshRejected
	}
	if response.StatusCode != http.StatusOK {
		return Tokens{}, ErrRefreshUnavailable
	}
	limited := io.LimitReader(response.Body, 32*1024)
	var tokens Tokens
	if err := json.NewDecoder(limited).Decode(&tokens); err != nil || tokens.AccessToken == "" || tokens.RefreshToken == "" {
		return Tokens{}, ErrRefreshUnavailable
	}
	return tokens, nil
}
