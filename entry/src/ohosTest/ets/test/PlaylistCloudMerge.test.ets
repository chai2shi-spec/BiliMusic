import { describe, it, expect } from '@ohos/hypium';
import { collectResurrectionBlockIds } from '../../../main/ets/service/PlaylistCloudMerge';

// collectResurrectionBlockIds 纯函数单测：云端墓碑 ∪ 本地直标墓碑的复活阻断集。
// 场景来源：「删除歌单 → 读取云端」每轮把快照原样恢复的缺陷修复（读取端只挡
// 云端新增，绝不删本地）。mergePlaylist / mergeTombstones 的合并语义由
// applyRemote 集成路径覆盖，不在此单测。

const TTL_MS: number = 60 * 24 * 60 * 60 * 1000;
const NOW: number = 1770000000000;

export default function playlistCloudMergeTest() {
  describe('PlaylistCloudMergeTest', () => {
    it('collectBlocksIdsFromBothMapsAndUnions', 0, () => {
      const cloud: Record<string, number> = { 'pl_a': NOW - 1000 };
      const local: Record<string, number> = { 'pl_b': NOW - 2000, 'pl_a': NOW - 3000 };
      const blocked: Set<string> = collectResurrectionBlockIds(cloud, local, TTL_MS, NOW);
      // 双表并集：云端与本地直标的 id 都在阻断集里
      expect(blocked.size).assertEqual(2);
      expect(blocked.has('pl_a')).assertTrue();
      expect(blocked.has('pl_b')).assertTrue();
    });

    it('collectDropsEntriesBeyondTtl', 0, () => {
      const cloud: Record<string, number> = {
        'pl_fresh': NOW - TTL_MS,          // 恰好压线（now - t === ttl）：保留
        'pl_edge_gone': NOW - TTL_MS - 1,  // 超窗 1ms：丢弃
        'pl_stale': NOW - 2 * TTL_MS       // 远超窗：丢弃
      };
      const local: Record<string, number> = { 'pl_local_gone': 1 };
      const blocked: Set<string> = collectResurrectionBlockIds(cloud, local, TTL_MS, NOW);
      expect(blocked.size).assertEqual(1);
      expect(blocked.has('pl_fresh')).assertTrue();
      expect(blocked.has('pl_edge_gone')).assertFalse();
      expect(blocked.has('pl_stale')).assertFalse();
      expect(blocked.has('pl_local_gone')).assertFalse();
    });

    it('collectSkipsDirtyEntriesAndToleratesEmptyMaps', 0, () => {
      const dirty: Record<string, number> = {
        'pl_ok': NOW - 1000,
        'pl_zero': 0,           // 0 = 非法（无删除时刻）
        'pl_neg': NOW - 5       // 负值时间戳：丢弃
      };
      // 脏数据与空表混合：只有合法条目进阻断集，空表输入不抛异常
      const blocked: Set<string> = collectResurrectionBlockIds(dirty, {}, TTL_MS, NOW);
      expect(blocked.size).assertEqual(1);
      expect(blocked.has('pl_ok')).assertTrue();
      const empty: Set<string> = collectResurrectionBlockIds({}, {}, TTL_MS, NOW);
      expect(empty.size).assertEqual(0);
    });

    it('collectKeysOnStringTableSurvivesParsedJsonShapes', 0, () => {
      // parseCloudTombstones 产物可能出现字符串 / 非有限数字（旧版本 / 手改文件），
      // 阻断集必须按类型逐条防御，而不是整表信任
      const raw: Record<string, number> = JSON.parse(
        '{"pl_a": 1770000000000, "pl_bad": "1770000000000"}') as Record<string, number>;
      const blocked: Set<string> = collectResurrectionBlockIds(raw, {}, TTL_MS, NOW);
      expect(blocked.size).assertEqual(1);
      expect(blocked.has('pl_a')).assertTrue();
      expect(blocked.has('pl_bad')).assertFalse();
    });
  });
}
