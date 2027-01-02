/* SAS OnDemand 9.04.01M9P06052025 sets END= on the last complete
   external group for both / and # pointers. Test alongside the one-line
   control. The reference manual restricts this use, but the actual
   external-file behavior differs from the instream DATALINES case.
   expect-rc: 0 */

data _null_;
  infile "tests/corpus/infile_end_extfile_multirec.dat" end=e;
  input a $6.;
  put "single a=" a " end=" e;
run;

data _null_;
  infile "tests/corpus/infile_end_extfile_multirec.dat" truncover end=e;
  input a $6. / b $6.;
  n + 1;
  put "slash  a=" a " b=" b " end=" e;
  if e then put "pairs=" n;
run;

data _null_;
  infile "tests/corpus/infile_end_extfile_multirec.dat" truncover end=e;
  input #1 a $6. #2 b $6.;
  put "hash   a=" a " b=" b " end=" e;
run;
