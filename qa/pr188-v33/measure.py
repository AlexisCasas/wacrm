"""Child process: only the kit's artifact verification (zip, image archive, compiled configuration). Its rusage is the measurement.
Usage: measure.py <kit.py> <artifact.zip>"""
import hashlib
import importlib.util
import pathlib
import sys

sys.dont_write_bytecode = True
kit_py, zip_path = pathlib.Path(sys.argv[1]), sys.argv[2]
spec = importlib.util.spec_from_file_location('kit', kit_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
digest = hashlib.sha256(pathlib.Path(zip_path).read_bytes()).hexdigest()  # read in one piece, as small as the verification itself reads it
mod.Kit(kit_py.parent).verify_artifact(zip_path, 'sha256:' + digest)
print('ACCEPTED')
