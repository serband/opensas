/* SAS 9.4 M9 reference for scripts/check_infile.py */
filename osraw temp;
data _null_; file osraw; put 'AB12'; put 'Q'; put; put 'XY0123'; run;
%macro pad(mode);
data _null_;
  infile osraw &mode lrecl=6 truncover length=n end=done;
  input x $ 1-2 y $ 3-6;
  put "REC&mode|" _n_= x= y= n= done=;
run;
%mend;
%pad(pad);
%pad(nopad);
data _null_;
  infile osraw pad lrecl=6 length=n end=done;
  input x $2. y bz4.;
  put 'RECBZ|' _n_= x= y= n= done=;
run;
filename osraw clear;
