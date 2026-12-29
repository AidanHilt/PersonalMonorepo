package kube_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"testing"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube/apitest"
)

func TestGetReportsMissingObject(t *testing.T) {
	cluster := apitest.New()
	client := cluster.Client(t)

	var pvc kube.PVC
	found, err := client.Get(context.Background(),
		kube.PVCAPIPath("staging", "data"), &pvc)
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	if found {
		t.Fatalf("a missing claim was reported as found")
	}
}

func TestGetReadsObject(t *testing.T) {
	cluster := apitest.New()
	cluster.PutPVC(kube.PVC{
		Metadata: kube.ObjectMeta{Namespace: "staging", Name: "data", UID: "uid-1"},
		Spec:     kube.PVCSpec{VolumeName: "pvc-1"},
	})
	client := cluster.Client(t)

	var pvc kube.PVC
	found, err := client.Get(context.Background(), kube.PVCAPIPath("staging", "data"), &pvc)
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	if !found || pvc.Spec.VolumeName != "pvc-1" || pvc.Metadata.UID != "uid-1" {
		t.Fatalf("claim %+v found=%v", pvc, found)
	}
}

func TestGetReportsForbidden(t *testing.T) {
	cluster := apitest.New()
	cluster.PutPVC(kube.PVC{Metadata: kube.ObjectMeta{Namespace: "staging", Name: "data"}})
	cluster.Deny(true)
	client := cluster.Client(t)

	var pvc kube.PVC
	_, err := client.Get(context.Background(), kube.PVCAPIPath("staging", "data"), &pvc)
	if !errors.Is(err, kube.ErrForbidden) {
		t.Fatalf("error %v; want ErrForbidden", err)
	}
}

func TestListCarriesResourceVersion(t *testing.T) {
	cluster := apitest.New()
	cluster.AddLonghornSnapshot(kube.LonghornSnapshot{
		Metadata: kube.ObjectMeta{Namespace: "longhorn-system", Name: "snap-1"},
		Spec:     kube.LonghornSnapshotSpec{Volume: "pvc-1"},
	})
	client := cluster.Client(t)

	var listed kube.List[kube.LonghornSnapshot]
	if err := client.List(context.Background(),
		kube.LonghornSnapshotsAPIPath("longhorn-system"), url.Values{}, &listed); err != nil {
		t.Fatalf("list: %v", err)
	}
	if listed.Metadata.ResourceVersion == "" {
		t.Fatalf("list carried no resourceVersion")
	}
	if len(listed.Items) != 1 || listed.Items[0].Metadata.Name != "snap-1" {
		t.Fatalf("items %+v", listed.Items)
	}
}

func TestWatchStreamsEvents(t *testing.T) {
	cluster := apitest.New()
	client := cluster.Client(t)

	var listed kube.List[kube.LonghornSnapshot]
	if err := client.List(context.Background(),
		kube.LonghornSnapshotsAPIPath("longhorn-system"), url.Values{}, &listed); err != nil {
		t.Fatalf("list: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	body, err := client.Watch(ctx, kube.LonghornSnapshotsAPIPath("longhorn-system"),
		listed.Metadata.ResourceVersion, time.Minute)
	if err != nil {
		t.Fatalf("watch: %v", err)
	}
	defer func() { _ = body.Close() }()

	cluster.AddLonghornSnapshot(kube.LonghornSnapshot{
		Metadata: kube.ObjectMeta{Namespace: "longhorn-system", Name: "snap-1"},
		Spec:     kube.LonghornSnapshotSpec{Volume: "pvc-1", CreateSnapshot: true},
	})

	decoder := json.NewDecoder(body)
	var event kube.WatchEvent
	if err := decoder.Decode(&event); err != nil {
		t.Fatalf("decode event: %v", err)
	}
	if event.Type != "ADDED" {
		t.Fatalf("event type %q; want ADDED", event.Type)
	}
	var snapshot kube.LonghornSnapshot
	if err := json.Unmarshal(event.Object, &snapshot); err != nil {
		t.Fatalf("decode object: %v", err)
	}
	if snapshot.Metadata.Name != "snap-1" {
		t.Fatalf("event object %+v", snapshot)
	}
}

func TestWatchReportsAnExpiredResourceVersionAtRequestTime(t *testing.T) {
	cluster := apitest.New()
	client := cluster.Client(t)

	var listed kube.List[kube.LonghornSnapshot]
	if err := client.List(context.Background(),
		kube.LonghornSnapshotsAPIPath("longhorn-system"), url.Values{}, &listed); err != nil {
		t.Fatalf("list: %v", err)
	}
	cluster.Expire()

	_, err := client.Watch(context.Background(), kube.LonghornSnapshotsAPIPath("longhorn-system"),
		listed.Metadata.ResourceVersion, time.Minute)
	if !errors.Is(err, kube.ErrExpired) {
		t.Fatalf("error %v; want ErrExpired", err)
	}
}

func TestWatchDeliversExpiryAsAnErrorEvent(t *testing.T) {
	cluster := apitest.New()
	client := cluster.Client(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	body, err := client.Watch(ctx, kube.LonghornSnapshotsAPIPath("longhorn-system"), "1", time.Minute)
	if err != nil {
		t.Fatalf("watch: %v", err)
	}
	defer func() { _ = body.Close() }()
	cluster.Expire()

	decoder := json.NewDecoder(body)
	event, err := nextErrorEvent(decoder)
	if err != nil {
		t.Fatalf("decode: %v", err)
	}
	var status struct {
		Code   int    `json:"code"`
		Reason string `json:"reason"`
	}
	if err := json.Unmarshal(event.Object, &status); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if event.Type != "ERROR" || status.Code != http.StatusGone {
		t.Fatalf("event %+v status %+v", event, status)
	}
}

func nextErrorEvent(decoder *json.Decoder) (kube.WatchEvent, error) {
	for {
		var event kube.WatchEvent
		if err := decoder.Decode(&event); err != nil {
			if errors.Is(err, io.EOF) {
				return kube.WatchEvent{}, err
			}
			return kube.WatchEvent{}, err
		}
		if event.Type == "ERROR" {
			return event, nil
		}
	}
}

func TestObjectPaths(t *testing.T) {
	tests := map[string]string{
		kube.PVCAPIPath("ns", "name"):                    "/api/v1/namespaces/ns/persistentvolumeclaims/name",
		kube.VolumeSnapshotAPIPath("ns", "name"):         "/apis/snapshot.storage.k8s.io/v1/namespaces/ns/volumesnapshots/name",
		kube.VolumeSnapshotContentAPIPath("name"):        "/apis/snapshot.storage.k8s.io/v1/volumesnapshotcontents/name",
		kube.LonghornSnapshotsAPIPath("longhorn-system"): "/apis/longhorn.io/v1beta2/namespaces/longhorn-system/snapshots",
		kube.LonghornBackupsAPIPath("longhorn-system"):   "/apis/longhorn.io/v1beta2/namespaces/longhorn-system/backups",
	}
	for got, want := range tests {
		if got != want {
			t.Fatalf("path %q; want %q", got, want)
		}
	}
}

func TestNewRejectsRelativeURL(t *testing.T) {
	if _, err := kube.New(kube.Config{BaseURL: "/api"}); err == nil {
		t.Fatalf("a relative base URL was accepted")
	}
}

func TestInClusterRequiresServiceHost(t *testing.T) {
	t.Setenv("KUBERNETES_SERVICE_HOST", "")
	if _, err := kube.InCluster(); err == nil {
		t.Fatalf("InCluster succeeded without a service host")
	}
}
