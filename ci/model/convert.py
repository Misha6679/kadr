# Переводит FER+ (Microsoft, MIT, ONNX Model Zoo) в Core ML и сверяет ответы.
import sys, json, numpy as np, onnx, coremltools as ct
from onnx import numpy_helper
from coremltools.models import datatypes, MLModel
from coremltools.models.neural_network import NeuralNetworkBuilder, quantization_utils
src, out = sys.argv[1:3]
m = onnx.load(src); W = {t.name: numpy_helper.to_array(t) for t in m.graph.initializer}
b = NeuralNetworkBuilder([("face", datatypes.Array(1, 1, 64, 64))], [("scores", datatypes.Array(1, 8))], disable_rank5_shape_mapping=True)
names = {"Input3": "face"}; nodes = list(m.graph.node); final = m.graph.output[0].name
minus = float(W["Constant339"]); div = float(W["Constant343"]); print("input", minus, div)
def nm(x): return names.get(x, x)
i = 0
while i < len(nodes):
    n = nodes[i]; t = n.op_type
    if t == "Sub":
        b.add_scale("norm", W=np.array([1 / div]), b=np.array([-minus / div]), has_bias=True, input_name="face", output_name=nodes[i + 1].output[0]); i += 2; continue
    if t == "Conv":
        w = W[n.input[1]]; add = nodes[i + 1]; assert add.op_type == "Add"
        b.add_convolution(n.output[0], kernel_channels=w.shape[1], output_channels=w.shape[0], height=3, width=3, stride_height=1, stride_width=1, border_mode="same", groups=1,
                          W=w.transpose(2, 3, 1, 0), b=W[add.input[1]].reshape(-1), has_bias=True, input_name=nm(n.input[0]), output_name=add.output[0]); i += 2; continue
    if t == "Relu": b.add_activation(n.output[0], "RELU", nm(n.input[0]), n.output[0])
    elif t == "MaxPool": b.add_pooling(n.output[0], 2, 2, 2, 2, "MAX", "VALID", nm(n.input[0]), n.output[0])
    elif t == "Dropout": names[n.output[0]] = nm(n.input[0])
    elif t == "Reshape":
        if n.input[0] in W: W[n.output[0]] = W[n.input[0]].reshape(-1, 1024)
        else: b.add_flatten_to_2d(n.output[0], nm(n.input[0]), n.output[0], axis=1)
    elif t == "MatMul":
        w = W[n.input[1]]; add = nodes[i + 1]; assert add.op_type == "Add"; o = "scores" if add.output[0] == final else add.output[0]
        b.add_batched_mat_mul(n.output[0], [nm(n.input[0])], o, W=w, bias=W[add.input[1]].reshape(-1), weight_matrix_rows=w.shape[0], weight_matrix_columns=w.shape[1]); i += 2; continue
    else: raise SystemExit(t)
    i += 1
b.spec.description.metadata.author = "Microsoft FERPlus, converted for Kadr"; b.spec.description.metadata.license = "MIT"
b.spec.description.metadata.shortDescription = "Facial expression: neutral, happiness, surprise, sadness, anger, disgust, fear, contempt"
full = MLModel(b.spec); small = quantization_utils.quantize_weights(full, 8, "linear")
if not isinstance(small, MLModel): small = MLModel(small)
small.save(out)
# Ответы исходной модели на тех же картинках (onnxruntime).
expected = json.load(open("ci/model/expected.json")); y, x = np.mgrid[0:64, 0:64]
def soft(o): o = np.array(o).reshape(-1); e = np.exp(o - o.max()); return e / e.sum()
tests = [np.round(128 + 100 * np.sin(x / 9) * np.cos(y / 7)), (x * 7 + y * 3) % 256] + [np.clip(128 + 60 * np.sin(x / (3 + k) + k) + 60 * np.cos(y / (15 - k * .5)), 0, 255) for k in range(20)]
for name, model in (("float32", full), ("8 bit", small)):
    gaps = [np.abs(np.array(e) - soft(model.predict({"face": a.astype(np.float32)[None, None]})["scores"])).max() for a, e in zip(tests, expected)]
    print(name, "largest difference", max(gaps), "typical", sorted(gaps)[len(gaps) // 2])
