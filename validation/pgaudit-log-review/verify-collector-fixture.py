import importlib.util
from pathlib import Path
import sys


verifier_path, log_path = map(Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location('audit_verifier', verifier_path)
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)
expected = "SELECT 'pgaudit multiline fixture first\npgaudit multiline fixture continuation'"
rows = verifier.audit_rows(log_path.read_bytes().decode('utf-8', errors='replace'))
if not any(len(row) >= 8 and expected in row[7] for row in rows):
    raise AssertionError('The verifier did not reconstruct the multiline statement from the collector log')
print('The verifier reconstructed the exact multiline SQL from the collector log.')
