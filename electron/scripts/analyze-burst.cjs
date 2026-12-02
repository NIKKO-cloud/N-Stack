#!/usr/bin/env node
const fs = require('node:fs');
const fsp = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const { parseArgs } = require('node:util');
const { NativeEngine } = require('../engine.cjs');

const modes = {
  review: '证据不足，手动比较',
  tripodAverage: '静态平均堆栈',
  alignedHQ: '配准后 HQ 融合',
  motionProtectedHQ: 'HQ 加局部运动保护',
};
const reasons = {
  duplicateInputs: '输入中有重复文件', unsupportedCFA: '当前诊断支持 Bayer RAW', smallImage: '画幅太小',
  missingCalibration: '传感器黑白电平无效', limitedSharpnessEvidence: '缺少可用于比较单帧清晰度的纹理',
  sharperOrSaferReference: '时间中点附近有清晰度或高光更合适的帧', bracketedExposure: '包围曝光，优先保住高光',
  captureOrderReference: '按拍摄时间选用了更靠近中点的一帧',
  noUsableSamples: '采样区没有足够的有效信号', illuminationChanged: '帧间亮度变化明显',
  insufficientDistributedMatches: '分布在画面不同位置的纹理不足以确定相机位移',
  partialCameraCoverage: '只在部分帧上可靠地估计了相机位移', stationaryAtMeasuredScales: '采样区域在所测尺度上稳定',
  localizedTemporalDisagreement: '扣除相机位移后仍有局部运动', alignmentPreferred: '帧间位移或局部差异影响直接平均',
  repeatableSubpixelFeatures: '静止区域有可重复跟踪的亚像素特征', insufficientComparisonRegions: '缺少可用于比较档位的裁片',
  inspectTradeoff: '实测裁片无法同时确认噪声、纹理和运动边缘满足筛选条件',
  incompleteStrengthMeasurements: '部分档位未能完成试算，报告中保留了已完成的测量',
  averageLosesMeasuredTexture: '平均输出的实测纹理下降',
  fullFrameCheckIncomplete: '全幅运动复核未完成，需要手动比较',
};
const pct = n => n == null ? '—' : (n * 100).toFixed(1) + '%';

async function main(argv) {
  const { values, positionals } = parseArgs({ args: argv, allowPositionals: true, options: {
    help: { type: 'boolean' }, quick: { type: 'boolean' }, json: { type: 'boolean' }, worker: { type: 'string' },
    export: { type: 'string' }, levels: { type: 'string' }, method: { type: 'string' },
    'static-detail': { type: 'boolean' }, 'no-gain': { type: 'boolean' },
  } });
  if (values.help) {
    console.log('用法  node electron/scripts/analyze-burst.cjs RAW文件夹 [选项]\n' +
      '  --quick           仅做输入诊断，跳过强度试算\n  --json            输出含 RAW 裁片坐标、估算依据和处理参数的报告\n' +
      '  --export 目录     导出建议档或指定档的 DNG\n  --levels 11-15     导出连续档，也可指定单档。23 为静态平均\n' +
      '  --method 方法     手动选择 fast、hq、motion、clean 或 average\n  --static-detail    对指定的 hq 或 motion 启用静态亚像素细调\n' +
      '  --no-gain         关闭 HQ 原有的合并后频率增益\n  --worker 路径     使用指定的 BurstWorker');
    return;
  }
  if (!positionals.length) throw Error('请指定 RAW 文件夹或同一组的 RAW 文件。');
  const method = values.method;
  if (method && !['fast','hq','motion','clean','average'].includes(method)) throw Error('未知的融合方法。');
  if ((method || values.levels || values['static-detail']) && !values.export) throw Error('指定导出参数时需要 --export 目录。');
  if (values['static-detail'] && !['hq','motion'].includes(method)) throw Error('--static-detail 需要指定 --method hq 或 motion。');
  let range;
  if (values.levels) {
    const parsed = /^(\d+)(?:-(\d+))?$/.exec(values.levels);
    if (!parsed) throw Error('请输入单档或连续范围，例如 13 或 1-22。');
    range = [Number(parsed[1]),Number(parsed[2] ?? parsed[1])];
    if (range[0] < 1 || range[1] > 23 || range[0] > range[1] || (range[1] === 23 && range[0] !== 23))
      throw Error('可比较 1–22 档，23 档需单独导出。');
  }
  const root = path.resolve(__dirname, '../..');
  const worker = values.worker || [path.join(root,'electron/.build/native-' + (process.arch === 'x64' ? 'x86_64' : process.arch), 'worker/BurstWorker'),
    path.join(root,'releases/burst-advisor/worker/BurstWorker')].find(fs.existsSync);
  if (!worker) throw Error('找不到 BurstWorker。请运行 python3 electron/scripts/build-native.py。');
  const paths = positionals.map(p => path.resolve(p));
  const temporary = await fsp.mkdtemp(path.join(os.tmpdir(),'burst-advice-'));
  const engine = new NativeEngine(path.resolve(worker), {...process.env, BURST_PHOTO_OUTPUT_DIR:temporary});
  let session;
  try {
    const report = await engine.run('analyze', {paths,measureStrengths: !values.quick,postMergeGain: !values['no-gain']});
    // Older standalone workers can still supply measurements and manual exports.
    // Their sparse-only average recommendation has no full-frame confirmation.
    if (report.route === 'tripodAverage' && report.fullFrameCheck?.changedWindows !== 0) {
      report.route = 'review';
      report.confidence = 'low';
      report.reasons = report.reasons.filter(reason => reason !== 'stationaryAtMeasuredScales');
      report.reasons.push('fullFrameCheckIncomplete');
      delete report.recommendedStrength;
      delete report.settings;
    }
    const exported = [];
    if (values.export) {
      const defaultLevel = method === 'average' ? 23 : report.recommendedStrength;
      if (!range && (defaultLevel == null || (method && method !== 'average'))) throw Error('请用 --levels 指定想导出的档位。');
      const [first,last] = range || [defaultLevel,defaultLevel];
      const average = first === 23;
      if (method && (method === 'average') !== average) throw Error('average 对应 23 档，其余方法使用 1–22 档。');
      if (!report.settings && !method && !average) throw Error('这组 RAW 需要用 --method 明确选择融合方法。');
      const settings = {mode: average ? 'single' : 'compare',strength:first,from:average?1:first,to:average?22:last,step:1,
        algorithm: 'Higher quality',tile:'Medium',search:'Medium',exposure:'Off',bitDepth:'Native'};
      if (method) {
        settings.algorithm = method === 'fast' ? 'Fast' : method === 'clean' ? 'Clean background' : 'Higher quality';
        settings.motionProtection = method === 'motion';
        settings.staticDetail = !!values['static-detail'];
      } else if (report.settings) {
        Object.assign(settings,{sourceFingerprint:report.settings.sourceFingerprint,referenceIndex:report.settings.referenceIndex,
          motionProtection:!average && report.settings.motionProtection,staticDetail:!average && report.settings.staticDetail});
      }
      if (!average) settings.postMergeGain = !values['no-gain'];
      const result = await engine.run('process',{paths,settings});
      session = result.session;
      const directory = path.resolve(values.export);
      await fsp.mkdir(directory,{recursive:true});
      for (const file of result.files) {
        const target = path.join(directory,path.basename(file.name));
        const staged = result.savedPath || path.join(temporary,'candidate-' + file.index + '.dng');
        if (!result.savedPath) await engine.run('export',{session,index:file.index,destination:staged});
        await fsp.copyFile(staged,target,fs.constants.COPYFILE_EXCL);
        exported.push(target);
        if (!values.json) console.log('已导出 ' + target);
      }
      if (result.issue) throw Error(result.issue);
    }
    if (values.json) { console.log(JSON.stringify({...report,exported},null,2)); return; }
    console.log('建议  ' + modes[report.route]);
    if (report.referenceName) console.log('主帧  ' + report.referenceName);
    if (report.settings?.staticDetail) console.log('静止区域可启用亚像素细调');
    for (const reason of report.reasons) console.log('  · ' + (reasons[reason] ?? reason));
    if (report.fullFrameCheck) {
      const {comparedFrames, changedWindows, witnesses} = report.fullFrameCheck;
      console.log('全幅 RAW 运动复核  ' + comparedFrames + ' 张与主帧比较，' +
        (changedWindows ? '检出局部变化' : '未检出显著局部变化'));
      if (witnesses.length) console.log('可放大检查的 RAW 坐标（左上为原点）  ' +
        witnesses.map(({area}) => '(' + area.x + ', ' + area.y + ')').join('、'));
    }
    if (report.inputGreenNoiseFraction != null) console.log('单帧绿色采样噪声估计  ' + pct(report.inputGreenNoiseFraction) + ' 满量程');
    if (report.averageRetention) console.log('直接平均时，5 像素周期纹理的最差方向预计保留  ' + pct(report.averageRetention['5']));
    if (report.maxCameraShiftPixels != null) console.log('相对主帧的最大估计位移  ' + report.maxCameraShiftPixels.toFixed(2) + ' 个 RAW 像素');
    if (report.probes.length) console.table(report.probes.map(p => ({
      档位:p.level, 暗部噪声比:pct(p.noiseRatio), 纹理响应比:pct(p.textureRatio), 运动边缘混入比例:pct(p.trailFraction),
    })));
    if (report.probeIssue) console.log('未完成的试算  ' + report.failedProbeLevel + ' 档，' + report.probeIssue);
    if (report.originalHQ22) console.log('同一主帧的原版 HQ 22 档运动边缘混入比例  ' + pct(report.originalHQ22.trailFraction));
    if (report.comparisonRange) console.log('优先比较  ' + report.comparisonRange.join('–') + ' 档');
    else if (report.recommendedStrength === 23) console.log('建议使用 23 档静态平均');
  } finally {
    try { if (session) await engine.run('release',{session}); }
    finally { await engine.close(); await fsp.rm(temporary,{recursive:true,force:true}); }
  }
}

main(process.argv.slice(2)).catch(error => { console.error(error.message); process.exitCode = 1; });
