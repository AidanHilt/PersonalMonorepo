package decision

import (
	"context"
	"errors"
	"fmt"
	"sort"

	storagev1 "k8s.io/api/storage/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	// longhornProvisioner provisions the volumes this function restores from.
	longhornProvisioner = "driver.longhorn.io"
	// defaultClassAnnotation marks the class a claim without a storageClassName
	// is provisioned through.
	defaultClassAnnotation = "storageclass.kubernetes.io/is-default-class"
)

// restoresUnderClass reports whether a claim created in this request is
// provisioned by Longhorn, which is the only case this function decides about.
//
// A claim that would not be Longhorn-provisioned is left alone: there is no
// Longhorn volume generation to restore into. Nothing is inferred, so an
// unreadable class, an ambiguous default, an absent class with no default at all
// and a class that cannot be read are all errors, which the caller turns into a
// refusal.
func (d *Decider) restoresUnderClass(ctx context.Context, request Request) (bool, error) {
	if request.StorageClassSpecified {
		if request.StorageClassName == "" {
			// An explicit empty class asks for no dynamic provisioning. It is not
			// the same request as an absent one, and it never selects the default.
			return false, nil
		}
		class, err := d.storageClass(ctx, request.StorageClassName)
		if err != nil {
			return false, err
		}
		return class.Provisioner == longhornProvisioner, nil
	}

	defaults, err := d.defaultStorageClasses(ctx)
	if err != nil {
		return false, err
	}
	switch len(defaults) {
	case 0:
		// No default class: the claim is provisioned by nothing today, and a class
		// marked default later would provision it then. That is not a claim this
		// function can call non-Longhorn.
		return false, errors.New(
			"no StorageClass is marked default, so the class this claim is provisioned through cannot be resolved",
		)
	case 1:
		return defaults[0].Provisioner == longhornProvisioner, nil
	default:
		names := make([]string, 0, len(defaults))
		for _, class := range defaults {
			names = append(names, class.Name)
		}
		return false, fmt.Errorf(
			"%d StorageClasses are marked default (%v), so the class this claim is provisioned through cannot be resolved",
			len(defaults), names,
		)
	}
}

// storageClass reads one StorageClass by name.
func (d *Decider) storageClass(ctx context.Context, name string) (*storagev1.StorageClass, error) {
	requestCtx, cancel := d.request(ctx)
	defer cancel()

	class, err := d.classes.Get(requestCtx, name, metav1.GetOptions{})
	if err != nil {
		return nil, fmt.Errorf("reading storageclass %s: %w", name, err)
	}
	if class.Provisioner == "" {
		return nil, fmt.Errorf("storageclass %s names no provisioner", name)
	}
	return class, nil
}

// defaultStorageClasses returns the cluster's default StorageClasses, ordered by
// name so a message about them is stable.
func (d *Decider) defaultStorageClasses(ctx context.Context) ([]storagev1.StorageClass, error) {
	requestCtx, cancel := d.request(ctx)
	defer cancel()

	list, err := d.classes.List(requestCtx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("listing storageclasses: %w", err)
	}
	defaults := make([]storagev1.StorageClass, 0, 1)
	for _, class := range list.Items {
		if class.Annotations[defaultClassAnnotation] != "true" {
			continue
		}
		if class.Provisioner == "" {
			return nil, fmt.Errorf("default storageclass %s names no provisioner", class.Name)
		}
		defaults = append(defaults, class)
	}
	sort.SliceStable(defaults, func(a, b int) bool { return defaults[a].Name < defaults[b].Name })
	return defaults, nil
}

// errNoPresentBackup is what selection reports when the plane confirms that none
// of a record's backups still has metadata.
var errNoPresentBackup = errors.New(
	"the backup plane holds no metadata for any backup this claim records",
)
