import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { FileTransferSlot, MAX_FILE_BYTES } from '../src/file-transfer.js';
import { AgentError, waitForAppReturn } from '../src/agent-client.js';

const bytes = Buffer.alloc(700003, 79);
const meta = {name:'selected.bin',mimeType:'application/octet-stream',size:bytes.length};
async function* payload(data = bytes) { yield data; }

test('stream accepts regular files, limits input size and keeps paths and credentials out of status', async () => {
  const slot = new FileTransferSlot();
  for (const field of [{size: MAX_FILE_BYTES+1},{name:'../file.exe'},{name:'/etc/test'},{size:0}])
    await assert.rejects(slot.upload({...meta,...field},payload(),true));
  await assert.rejects(slot.upload({...meta,size:60*1024*1024},payload()), /limit/);
  const offer = await slot.upload(meta,payload(),true);
  assert.ok(!JSON.stringify(slot.status()).includes(offer.streamKey!));
  assert.throws(()=>slot.download(offer.id));
  assert.throws(()=>slot.finish(offer.id,'received'));
  assert.equal(slot.cancel(offer.id),true);
  assert.equal(slot.cancel(offer.id),false);
});

test('stream batches, offset validation, idempotent commit and receipt, expiry and cancellation', async () => {
  let now=1;
  const slot = new FileTransferSlot({now:()=>now,ttlMs:10});
  const {id,streamKey}=await slot.upload(meta,payload(),true);
  const request = async (fields:object) => {
    const frames: Record<string,any>[]=[];
    await slot.streamFrame({id,streamKey,...fields},msg=>frames.push(msg));
    return frames;
  };
  const pull=(offset:number)=>request({type:'file_pull',offset});
  const receipt={type:'file_receipt',state:'received',location:'downloads'};
  const commit={type:'file_commit'};
  assert.equal((await request({...receipt,id:randomUUID()}))[0]?.type,'file_error');
  assert.equal((await pull(16384))[0]?.type,'file_error');
  const first=await pull(0);
  assert.equal(first.length,32);
  assert.ok(first.every(frame=>JSON.stringify(frame).length<32768));
  assert.equal((await request(commit))[0]?.type,'file_error');
  assert.equal((await request(receipt))[0]?.type,'file_error');
  now+=8;
  slot.disconnect();
  assert.equal(slot.status()?.state,'interrupted');
  const last=await pull(32*16384);
  assert.deepEqual(Buffer.concat([...first,...last].map(frame=>Buffer.from(frame.data,'base64'))),bytes);
  assert.equal(slot.status()?.transferred,524288);
  now+=8;
  assert.equal((await request(commit))[0]?.type,'file_ready');
  assert.equal((await request(commit))[0]?.type,'file_ready');
  assert.equal(slot.cancel(id),false);
  assert.equal((await request(receipt))[0]?.type,'file_ack');
  assert.equal((await request(receipt))[0]?.type,'file_ack');
  assert.equal((await request({...receipt,location:'gallery'}))[0]?.type,'file_error');
  assert.equal((await pull(0))[0]?.type,'file_error');
  for(const state of ['declined','failed','cancelled']) {
    const next=await slot.upload(meta,payload(),true);
    assert.equal((await request({type:'file_receipt',id:next.id,streamKey:next.streamKey,state}))[0]?.type,'file_ack');
    assert.equal(slot.status()?.state,state);
  }
  const pending=await slot.upload(meta,payload(),true);
  now+=11;
  assert.equal((await request({type:'file_pull',id:pending.id,streamKey:pending.streamKey,offset:0}))[0]?.type,'file_error');
  assert.equal(slot.status()?.state,'expired');
});

const condition = {packageName:'example.app',resourceId:'result',absent:false};
test('picker handoff waits for original control, ignores a different app and requires positive result evidence', async () => {
  const taskHandle = randomUUID();
  let reads=0, waits=0;
  const result = await waitForAppReturn({
    command: async (method,_,target) => {
      assert.equal(method,'state'); assert.deepEqual(target,{taskHandle});
      if (++reads===1) throw new AgentError('PHOTO_PICKER_HANDOFF','');
      if (reads===2) throw new AgentError('LOCAL_INPUT_INTERRUPTED','');
      return {packageName:reads===3?'other.app':'example.app',nodes:reads===4?[]:[{id:'fresh',resourceId:'result'}]};
    },
    waitForControl: async handle => { assert.equal(handle,taskHandle); waits++; return {state:'active'}; },
    release: async () => assert.fail('successful task should remain usable')
  },taskHandle,condition,6000);
  assert.equal(reads,5); assert.equal(waits,1);
  assert.equal(result.resultMarkerMatched,true); assert.equal(result.selectionVerified,false);
});

test('return timeout and unexpected errors release once, never reacquire', async () => {
  for (const code of ['NO_WINDOW','DISCONNECTED','PROTECTED_APP']) {
    let releases = 0;
    await assert.rejects(waitForAppReturn({
      command:async()=>{throw new AgentError(code,'');},
      waitForControl:async()=>assert.fail(),
      release:async handle=>{ assert.equal(handle,'same');releases++;return {}; }
    },'same',condition,40), {code:code==='NO_WINDOW'?'RETURN_TIMEOUT':code});
    assert.equal(releases,1);
  }
});
