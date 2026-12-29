/* GH#123 PR2: OPTIONS MEMSIZE= opts PROC SORT into the bounded external merge
   sorter. This fixture forces multiple spills and pins stable tie-breaking,
   mixed character case, special missing ordering, and OUT= metadata. */
options memsize=64k;
data d;
  length grp $8 note $12;
  do i=1 to 5000;
    grp = scan('alpha BETA Alpha beta gamma ALPHA', mod(i, 6) + 1, ' ');
    val = mod(i*13, 1009) - 500;
    if mod(i, 23) = 0 then val = .A;
    else if mod(i, 41) = 0 then val = .;
    note = cats('n', mod(i, 5));
    output;
  end;
run;
proc sort data=d out=s; by grp descending val; run;
proc print data=s(obs=20) noobs; run;
proc sort data=s; by grp val; run;
proc print data=s(obs=10) noobs; run;
