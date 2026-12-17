"""Build offline small0 Core ML assets. Run from a clean build directory with
CPJKU/beat_this b95c8ab0c58c2d9fcfd40508ae8dffbc05ac4f5c on PYTHONPATH.
Python 3.10 (3.9 needs postponed annotations in beat_tracker.py), torch/torchaudio 2.6, coremltools 8.3, numpy 1.26, einops 0.8.2,
rotary-embedding-torch 0.9.2. See plugin README for checkpoint URL.
"""
import inspect, hashlib
from pathlib import Path
import torch
import coremltools as ct
from beat_this.model.beat_tracker import BeatThis
from beat_this.preprocessing import LogMelSpect
from beat_this.utils import replace_state_dict_key

torch.set_num_threads(3)
path = Path('small0.ckpt')
assert hashlib.sha256(path.read_bytes()).hexdigest() == '6074be2c4d490c5f6101fcc374a1ec72ae93456e23bb6019783b849f5dc7d47b'
ckpt = torch.load(path, map_location='cpu', weights_only=True)
model = BeatThis(**{k:v for k,v in ckpt['hyper_parameters'].items() if k in inspect.signature(BeatThis).parameters})
model.load_state_dict(replace_state_dict_key(ckpt['state_dict'], 'model.', ''))
model.eval()
LogMelSpect().spect_class.mel_scale.fb.numpy().tofile('mel.bin')

class Predictor(torch.nn.Module):
    def __init__(self):
        super().__init__()
        self.model = model
    def forward(self, mel):
        pred = self.model(mel)
        return torch.stack([pred['beat'], pred['downbeat']], dim=-1)

with torch.no_grad():
    torch.manual_seed(7)
    sample = torch.rand(1, 750, 128)
    net = Predictor().eval()
    ref = net(sample)
    traced = torch.jit.trace(net, sample, check_trace=False)
    torch.testing.assert_close(traced(sample), ref)
    out = ct.convert(traced, inputs=[ct.TensorType(name='mel',shape=sample.shape)],
                     outputs=[ct.TensorType(name='scores')], minimum_deployment_target=ct.target.macOS13,
                     compute_precision=ct.precision.FLOAT32, skip_model_load=True)
    out.save('BeatThis.mlpackage')
