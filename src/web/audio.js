'use strict';
// Decoding and playback happen on the window side, never on a frame tick.
// A voice may finish decoding after its slot has stopped or been stolen.
function soundOutput() {
  const clips=new Map(), voices=new Map();
  let context, muted=false, focused=true;
  function unlock() {
    if (!window.AudioContext) return;
    if (!context) context=new AudioContext({latencyHint:'interactive'});
    if (focused && context.state==='suspended') context.resume().catch(()=>{});
  }
  function stop(id) {
    const v=voices.get(id);
    if (!v) return;
    voices.delete(id);
    if (v.node) {v.node.onended=null;v.node.stop();v.node.disconnect();}
    v.gain?.disconnect(); v.pan?.disconnect();
  }
  function reset() {
    for (const id of voices.keys()) stop(id);
    clips.clear();
    context?.close().catch(()=>{});context=null;
  }
  function apply(v) {
    if (!v.gain) return;
    const now=context.currentTime;
    v.gain.gain.setTargetAtTime(muted?0:v.volume,now,.012);
    v.pan.pan.setTargetAtTime(Math.max(-1,Math.min(v.balance,1)),now,.012);
    v.node.playbackRate.value=v.pause?0:1;
  }
  function message(data,worker) {
    const {id,h,token}=data;
    switch (data.sound) {
      case 'data': clips.set(h,{bytes:data.bytes});break;
      case 'release': clips.delete(h);break;
      case 'stop': stop(id);break;
      case 'mix': {
        const a=data.values;
        for (let i=0;i<a.length;i+=3) {
          const v=voices.get(a[i]);
          if (!v) continue;
          v.volume=a[i+1];v.balance=a[i+2];v.pause=data.pause;apply(v);
        }
        break;
      }
      case 'play': {
        stop(id);unlock();
        const clip=clips.get(h),v={volume:0,balance:0,pause:false};
        voices.set(id,v);
        const end=()=>{
          if (voices.get(id)!==v) return;
          stop(id);worker.postMessage({ended:[id,token]});
        };
        if (!context || !clip) return end();
        if (!clip.ready) {
          clip.ready=context.decodeAudioData(clip.bytes);
          delete clip.bytes;
        }
        clip.ready.then(buffer=>{
          if (voices.get(id)!==v) return;
          v.node=context.createBufferSource();v.node.buffer=buffer;v.node.loop=data.loop;
          v.gain=context.createGain();v.gain.gain.value=0;
          v.pan=context.createStereoPanner();
          v.node.connect(v.gain).connect(v.pan).connect(context.destination);
          v.node.onended=end;apply(v);v.node.start();
        }).catch(e=>{console.warn('Audio clip unavailable:',e.message);end();});
        break;
      }
    }
  }
  return {unlock,message,reset,focus(value) {
    focused=value;
    if (!context) return;
    if (value) unlock();else context.suspend().catch(()=>{});
  },mute() { muted=!muted;for (const v of voices.values()) apply(v);return muted; }};
}
