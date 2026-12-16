package cluster

import "testing"

func TestGetExpectedReplicas(t *testing.T) {
	const (
		harvester   = "harvester-system/harvester"
		webhook     = "harvester-system/harvester-webhook"
		rancher     = "cattle-system/rancher"
		nodeManager = "harvester-system/harvester-node-manager-webhook"
		virtAPI     = "harvester-system/virt-api"
		csiAttacher = "longhorn-system/csi-attacher"
	)

	// Rows measured on real clusters.
	tests := []struct {
		name       string
		nodes      int
		controller int
		etcd       int
		want       map[string]int
	}{
		{"1 node", 1, 1, 1, map[string]int{harvester: 1, webhook: 1, rancher: 1, nodeManager: 1, virtAPI: 1, csiAttacher: 3}},
		{"2 nodes", 2, 1, 1, map[string]int{harvester: 2, webhook: 2, rancher: 2, nodeManager: 2, virtAPI: 2, csiAttacher: 3}},
		{"3 management nodes", 3, 3, 3, map[string]int{harvester: 3, webhook: 3, rancher: 3, nodeManager: 3, virtAPI: 2, csiAttacher: 3}},
		{"1 management + 2 workers", 3, 1, 1, map[string]int{harvester: 3, webhook: 3, rancher: 3, nodeManager: 3, virtAPI: 2}},
		{"3 management + 1 worker", 4, 3, 3, map[string]int{harvester: 3, webhook: 3, rancher: 3, nodeManager: 3}},
		{"2 management + witness + worker", 4, 2, 3, map[string]int{harvester: 2, webhook: 2, rancher: 2, nodeManager: 3}},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			c := DefaultClusterConfig()
			c.NodeCount, c.ControllerCount, c.EtcdCount = tt.nodes, tt.controller, tt.etcd
			for key, want := range tt.want {
				if got := c.GetExpectedReplicas(key); got != want {
					t.Errorf("%s: got %d replicas, want %d", key, got, want)
				}
			}
		})
	}
}
