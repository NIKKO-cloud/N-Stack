const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { NativeEngine } = require('../electron/engine.cjs');

async function verify(worker, root) {
  const folder = path.join(root, 'fractional');
  const paths = (await fs.readdir(folder)).sort().map(name => path.join(folder, name));
  const engine = new NativeEngine(worker, {...process.env, BURST_PHOTO_OUTPUT_DIR: root,
    BURST_PHOTO_WORKSPACE_DIR: path.join(root, 'work')});
  try {
    const hello = await engine.run('hello');
    assert.equal(hello.protocol, 1);
    assert.ok(hello.capabilities.includes('fullFrameMotionCheck'));
    const advice = await engine.run('analyze', {paths, measureStrengths: false});
    const reversed = await engine.run('analyze', {paths: [...paths].reverse(), measureStrengths: false});
    assert.equal(reversed.settings.sourceFingerprint, advice.settings.sourceFingerprint);
    assert.equal(reversed.referenceIndex, advice.referenceIndex);
    const duplicate = await engine.run('analyze', {paths: [paths[0], paths[0]]});
    assert.ok(duplicate.reasons.includes('duplicateInputs'));
    await assert.rejects(engine.run('process', {paths: paths.slice(1), settings: advice.settings}), {code: 'burstChanged'});
    const settings = {mode:'single',strength:13,from:1,to:22,step:1,algorithm:'Higher quality',
      tile:'Medium',search:'Medium',exposure:'Off',bitDepth:'Native'};
    for (const extra of [{strength:23,motionProtection:true}, {algorithm:'Fast',staticDetail:true}, {referenceIndex:120}])
      await assert.rejects(engine.run('process',{paths,settings:{...settings,...extra}}));
    for (const [name, extra] of [['legacy',{}],['disabled',{motionProtection:false,staticDetail:false,postMergeGain:true}]]) {
      const result = await engine.run('process', {paths,settings:{...settings,...extra}});
      await fs.copyFile(result.savedPath,path.join(root,name+'.dng'));
      await engine.run('release',{session:result.session});
    }
    const compare = await engine.run('process',{paths,settings:{...advice.settings,mode:'compare',from:1,to:22,step:1}});
    assert.equal(compare.issue,null);
    assert.deepEqual(compare.files.map(f=>f.level),Array.from({length:22},(_,i)=>i+1));
    assert.ok(compare.files.every(f=>f.name.startsWith(path.parse(advice.referenceName).name+'_merged_')));
    const view = await engine.run('preview',{session:compare.session,index:21,reference:0,
      viewport:{width:128,height:96,zoom:1,centerX:0.5,centerY:0.5}});
    assert.equal(view.rgba.length,view.width*view.height*4);
    await engine.run('export',{session:compare.session,index:12,destination:path.join(root,'selected.dng')});
    await engine.run('release',{session:compare.session});
    await assert.rejects(engine.run('preview',{session:compare.session,index:12}),/closed/);
  } finally { await engine.close(); }
}
verify(...process.argv.slice(2)).catch(error => { console.error(error); process.exitCode = 1; });
