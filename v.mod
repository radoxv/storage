Module {
	name: 'storage'
	description: 'Explicit-lifetime V storage engine library: transactional KV store with savepoints and fallible cursors, CRC32C append-only journal with snapshots and replay, checksummed fixed-size pager with Clock buffer pool and free-page bitmap, write-ahead log with idempotent redo/undo recovery and group commit, page-backed B+tree/manifest/LSM indexes, and Snapshot Isolation MVCC with horizon-safe vacuum'
	version: '0.1.2'
	license: 'MIT'
	author: 'Lukasz Radkiewicz'
	repo_url: 'https://github.com/radoxv/storage'
	repo_branch: 'main'
	dependencies: [
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
	]
}
